defmodule IxwayWeb.APIContract do
  @moduledoc """
  Ixway's version-matched API description.

  Provider request bodies remain intentionally open. Ixway preserves unknown
  fields and matching-dialect bytes, so copying a vendor schema here would
  both drift and falsely claim that the gateway owns that provider contract.
  The OpenAPI document instead owns Ixway's paths, authentication, extension
  fields, response headers, control APIs, and telemetry APIs.

  Errors come in exactly two shapes, and every operation's error responses
  reference one of two schemas (ADR-0136): `Error`, ixway's own envelope, for
  every ixway-owned operation, and `ProviderError` for the provider-dialect
  routes, which answer in their vendor's shape. `IxwayWeb.MachineApi.dialect?/1`
  picks between them here exactly as it does on the wire. `Error` carries
  `IxwayWeb.ErrorEnvelope.statuses/0` as `x-ixway-status-by-type`, so the
  document states the one status each published type is answered under.
  """

  alias Ixway.Batches.RequestHeaders
  alias Ixway.ClientContract
  alias Ixway.Gateway.{KeyCache, Registry}
  alias Ixway.Observe.Harness
  alias Ixway.Shape.Retrieval
  alias IxwayWeb.APIContract.{Operations, Schemas}
  alias IxwayWeb.MachineApi

  @doc "The operation inventory rendered by the human API reference."
  @spec operations() :: [map()]
  defdelegate operations(), to: Operations, as: :all

  @doc "The OpenAPI 3.1 document served by the running release."
  @spec openapi() :: map()
  def openapi do
    %{
      "openapi" => "3.1.0",
      "info" => %{
        "title" => "Ixway API",
        "version" => version(),
        "description" =>
          "Version-matched Ixway gateway, control-plane, and execution-telemetry contracts. " <>
            "Provider request objects remain open so vendor fields pass through without Ixway owning a stale copy of their schemas."
      },
      "externalDocs" => %{"description" => "Human API reference", "url" => "/api-docs"},
      "servers" => [%{"url" => "/", "description" => "This Ixway instance"}],
      "tags" => Enum.map(tags(), &%{"name" => &1}),
      "paths" => paths(),
      "components" => Schemas.components()
    }
  end

  @doc """
  The minimal, non-secret instance descriptor.

  It publishes three numbers that answer three questions, and only one of
  them is its own: `schema_version` is the shape of this document, `version`
  is the running release, and `contract_version` is the conformance major
  that `/conformance/v1` is named for. The descriptor republishes the client
  contract's `authentication` and `ingress_dialects` and names its
  `client_policy_field`, so its shape moves with that contract's
  `schema_version` rather than being counted separately — the two drifted to
  1.0 and 1.1 when the policy field was added to both.
  """
  @spec instance() :: map()
  def instance do
    contract = ClientContract.client()

    %{
      "schema_version" => contract["schema_version"],
      "product" => "ixway",
      "version" => version(),
      "contract_version" => ClientContract.version(),
      "documentation_url" => "/api-docs",
      "openapi_url" => "/openapi.json",
      "conformance_url" => "/conformance/v#{ClientContract.version()}",
      "client_policy_field" => "ixway_client",
      "models_url" => "/v1/models",
      "subscription_usage" => %{"url" => "/v1/ixway/subscription-usage", "schema_version" => 1},
      "management" => %{
        "contract_url" => "/conformance/v1/management-contract.json",
        "authentication" => "installation_assertion",
        "optional" => %{
          "tenant_runtime_metrics" => %{
            "schema_version" => 1,
            "url" => "/internal/management/v2/runtime/metrics/tenant",
            "authentication" => "shared_runtime_assertion"
          }
        }
      },
      "ingress_dialects" => contract["ingress_dialects"],
      # Served beside the chat dialects but not one of them: passthrough-only
      # to an OpenAI Chat backend, never streamed or translated (ADR-0293).
      "embeddings" => %{
        "dialect" => "openai_embeddings",
        "canonical_path" => "/v1/embeddings",
        "base_url_suffix" => "/v1",
        "streaming" => false,
        "translated" => false
      },
      # The control MCP a person's harness calls with an `ixm_` MCP token.
      "control_mcp" => %{
        "url" => "/api/mcp",
        "transport" => "streamable_http",
        "authentication" => ["authorization-bearer"]
      },
      "authentication" => contract["authentication"],
      "telemetry" => %{
        "traces_url" => "/v1/traces",
        "logs_url" => "/v1/logs",
        "annotation_base_url" => "/api/telemetry"
      },
      "features" => %{
        "model_routing" => true,
        "route_economics" => true,
        "system_one_api" => true,
        "authenticated_client_policy" => true,
        "durable_batches" => true,
        "subscription_usage" => true,
        "execution_telemetry" => true,
        "shaped_original_retrieval" => Retrieval.enabled?()
      }
    }
  end

  @doc """
  Readiness without a provider call or database query.

  A draining node is not ready whatever else holds: it is finishing its
  in-flight requests on the way down (ADR-0176), and a load balancer should
  send new work elsewhere. It still serves what does arrive.

  Application readiness also permits setup without a backend or inference grant.
  Both surfaces require current managed identity authority on this node's boot.
  Neither a persisted receipt nor HTTP liveness proves that authority is fresh.
  """
  @spec readiness(:inference | :application) :: {:ok, map()} | {:error, map()}
  def readiness(surface \\ :inference)

  def readiness(surface) when surface in [:inference, :application] do
    cond do
      Ixway.Drain.draining?() ->
        {:error, %{"status" => "draining", "reason" => "node_stopping"}}

      not Ixway.ManagedAuthority.installation?() ->
        {:error, %{"status" => "not_ready", "reason" => "managed_authority_unavailable"}}

      surface == :application ->
        {:ok, %{"status" => "ready"}}

      Ixway.ManagedAuthority.inference_ready() != :ok ->
        {:error, %{"status" => "not_ready", "reason" => "inference_not_allowed"}}

      not KeyCache.fresh?() ->
        {:error, %{"status" => "not_ready", "reason" => "credential_authority_unavailable"}}

      Registry.backends() == [] ->
        {:error, %{"status" => "not_ready", "reason" => "no_routable_backends"}}

      true ->
        {:ok, %{"status" => "ready"}}
    end
  rescue
    ArgumentError -> {:error, %{"status" => "not_ready", "reason" => "registry_unavailable"}}
  end

  def readiness(_),
    do: {:error, %{"status" => "not_ready", "reason" => "invalid_readiness_surface"}}

  defp version do
    case Application.spec(:ixway, :vsn) do
      nil -> "unknown"
      value -> to_string(value)
    end
  end

  defp tags, do: operations() |> Enum.map(& &1.tag) |> Enum.uniq()

  defp paths do
    Enum.reduce(operations(), %{}, fn operation, paths ->
      document =
        %{
          "operationId" => operation.id,
          "summary" => operation.summary,
          "tags" => [operation.tag],
          "security" => security(operation.auth),
          "responses" => operation.response |> responses() |> error_schema(operation.path)
        }
        |> put_request(operation.request)
        |> put_parameters(operation.path, operation.method)
        |> put_description(operation.id)

      Map.update(paths, operation.path, %{operation.method => document}, fn methods ->
        Map.put(methods, operation.method, document)
      end)
    end)
  end

  defp security(:none), do: []

  defp security(:model),
    do: [%{"IxwayKey" => []}, %{"CompatibleAPIKey" => []}, %{"ModelBearer" => []}]

  defp security(:telemetry), do: [%{"TelemetryKey" => []}, %{"TelemetryBearer" => []}]
  defp security(:admin), do: [%{"AdminBearer" => []}]
  defp security(:management), do: [%{"ManagementAssertion" => []}]
  defp security(:tenant_runtime), do: [%{"TenantRuntimeAssertion" => []}]
  defp security(:management_bootstrap), do: [%{"ManagementBootstrap" => []}]
  defp security(:metrics), do: [%{}, %{"MetricsBearer" => []}]
  defp security(:mcp), do: [%{"MCPBearer" => []}]

  defp put_description(operation, "getMetrics") do
    Map.put(
      operation,
      "description",
      "A configured scrape token requires MetricsBearer. " <>
        "Without one, only a loopback, private or link-local socket peer may scrape; " <>
        "forwarded headers do not grant access. Disabled or disallowed public peers receive 404."
    )
  end

  defp put_description(operation, _id), do: operation

  defp put_request(operation, nil), do: operation

  defp put_request(operation, :codex_transition) do
    Map.put(operation, "requestBody", %{
      "required" => false,
      "description" =>
        "For action=reconnect, send credentials (the complete auth.json object or JSON string), " <>
          "ownership_confirmed=true and expected_revision from current account metadata. " <>
          "Reconnect preserves policy, label and backend identity. Other lifecycle actions need no body.",
      "content" => %{"application/json" => %{"schema" => Schemas.ref("OpenObject")}}
    })
  end

  defp put_request(operation, :otlp) do
    Map.put(operation, "requestBody", %{
      "required" => true,
      "content" => %{
        "application/json" => %{"schema" => Schemas.ref("OpenObject")},
        "application/x-protobuf" => %{"schema" => %{"type" => "string", "format" => "binary"}}
      }
    })
  end

  defp put_request(operation, schema) do
    Map.put(operation, "requestBody", %{
      "required" => true,
      "content" => %{"application/json" => %{"schema" => Schemas.request_schema(schema)}}
    })
  end

  defp inference_parameters(path)
       when path in ~w(/v1/messages /v1/messages/count_tokens /v1/chat/completions /v1/completions /v1/embeddings /v1/responses /v1beta/models/{model}:generateContent /v1beta/models/{model}:streamGenerateContent /v1beta/models/{model}:countTokens) do
    controls =
      for name <- RequestHeaders.names() ++ ~w(x-ixway-priority x-ixway-session-id x-ixway-policy) do
        %{
          "name" => name,
          "in" => "header",
          "required" => false,
          "schema" => Schemas.request_header_schema(name),
          "description" =>
            "Optional Ixway request control. Constraints tighten the selected profile; priority is a scheduling hint, not durable submission. Session identity enables affinity. Policies must be operator-declared."
        }
      end

    controls ++
      identity_parameters() ++
      [
        %{
          "name" => "x-ixway-harness",
          "in" => "header",
          "required" => false,
          "schema" => %{
            "type" => "string",
            "enum" => Harness.header_values()
          },
          "description" =>
            "Client-reported originating harness, never authorization. Exactly one known value is accepted; invalid or duplicate values are ignored. Captured as provenance and stripped before provider egress. The opening request defines the session's harness."
        },
        %{
          "name" => "x-ixway-work-context",
          "in" => "header",
          "required" => false,
          "schema" => %{
            "type" => "string",
            "maxLength" => 1024,
            "contentMediaType" => "application/json",
            "contentSchema" => %{
              "type" => "object",
              "additionalProperties" => false,
              "minProperties" => 1,
              "properties" => %{
                "name" => %{"type" => "string", "minLength" => 1, "maxLength" => 120},
                "repository" => %{"type" => "string", "minLength" => 1, "maxLength" => 240},
                "workspace" => %{"type" => "string", "minLength" => 1, "maxLength" => 400}
              }
            }
          },
          "description" =>
            "Descriptive client-reported work context, never authorization. One JSON object with only name (120 UTF-8 bytes), canonical host/owner/repository (240 bytes), and absolute or ~/ workspace (400 bytes); at least one field is required. The complete header is limited to 1024 UTF-8 bytes. Unknown keys, invalid/control-bearing values, duplicate headers or JSON fields are ignored. Home prefixes are scrubbed; provenance persists without raw capture and is stripped before provider egress. Opening-request context precedes body metadata and observed context; extraction and disclosure still require their own permissions."
        }
      ]
  end

  defp inference_parameters(_path), do: []

  defp identity_parameters do
    assertions =
      for {_field, name} <- ClientContract.client()["model_assertions"] do
        request_parameter(
          name,
          "Optional client assertion for execution correlation, never authorization. " <>
            "Project scope comes from the model key. Values are bounded to 255 bytes."
        )
      end

    identities =
      for {name, description} <- [
            {"x-ixway-agent-id",
             "Actor within the session; an asserted agent is a subagent until the session's edge set establishes its role."},
            {"x-ixway-parent-agent-id",
             "Actor that spawned this subagent; send with the child's agent ID and shared session ID."},
            {"x-ixway-user",
             "Client-asserted user attribution; overrides body user and grants no access."},
            {"x-ixway-task-id",
             "Optional System One outcome unit within an asserted session; 1 to 128 bytes. Does not widen judgment reuse."},
            {"traceparent",
             "W3C trace context for correlating this model request with execution telemetry."},
            {"tracestate",
             "Companion W3C trace state; backend policy controls trace-context forwarding."}
          ],
          do: request_parameter(name, description)

    assertions ++ identities
  end

  defp request_parameter(name, description),
    do: %{
      "name" => name,
      "in" => "header",
      "required" => false,
      "schema" => Schemas.string(),
      "description" => description
    }

  defp economics_parameters(path)
       when path in ~w(/v1/messages /v1/chat/completions /v1/responses /v1/systemone) do
    for {name, description} <- [
          {"x-ixway-quote", "Signed exact-request quote; mismatch or expiry refuses dispatch"},
          {"x-ixway-max-cost-usd", "Decimal USD ceiling; requires a sufficient upper-bound quote"}
        ] do
      %{
        "name" => name,
        "in" => "header",
        "required" => false,
        "schema" => Schemas.string(),
        "description" => description
      }
    end
  end

  defp economics_parameters("/v1/ixway/requests/{id}"),
    do: [
      %{
        "name" => "x-ixway-receipt-token",
        "in" => "header",
        "required" => false,
        "schema" => Schemas.string(),
        "description" => "Signed same-key reference for pending reconciliation"
      }
    ]

  defp economics_parameters(_), do: []

  defp query_parameters("get", path)
       when path in ~w(/api/admin/org/tree /api/admin/org/principals /api/admin/org/units),
       do: [
         query_parameter(
           "project_id",
           "Project to read; defaults to the default project and remains bounded by current authority."
         )
       ]

  defp query_parameters("get", "/api/admin/org/identities"),
    do: [
      query_parameter(
        "principal_id",
        "Optionally filter bindings to one principal within current authority."
      )
    ]

  defp query_parameters("get", "/readyz"),
    do: [
      %{
        "name" => "surface",
        "in" => "query",
        "required" => false,
        "schema" => %{
          "type" => "string",
          "enum" => ["inference", "application"],
          "default" => "inference"
        },
        "description" =>
          "Application setup requires current identity authority but no backend or inference grant. Inference also requires routing and credential state. Neither probes a provider."
      }
    ]

  defp query_parameters("delete", "/api/admin/operations/{operation_id}"),
    do: [
      %{
        "name" => "confirm_worker_stopped",
        "in" => "query",
        "required" => false,
        "schema" => %{"type" => "boolean", "default" => false},
        "description" =>
          "Confirm the running worker has stopped. A live matching job blocks recovery. Reconciliation records an unknown worker outcome."
      }
    ]

  defp query_parameters(_method, _path), do: []

  defp query_parameter(name, description),
    do: %{
      "name" => name,
      "in" => "query",
      "required" => false,
      "schema" => Schemas.uuid(),
      "description" => description
    }

  defp put_parameters(operation, path, method) do
    parameters =
      Regex.scan(~r/{([^}]+)}/, path, capture: :all_but_first)
      |> List.flatten()
      |> Enum.map(fn name ->
        %{
          "name" => name,
          "in" => "path",
          "required" => true,
          "schema" => %{"type" => "string"}
        }
      end)

    parameters =
      parameters ++
        inference_parameters(path) ++ economics_parameters(path) ++ query_parameters(method, path)

    if parameters == [], do: operation, else: Map.put(operation, "parameters", parameters)
  end

  defp responses({:management, definition}),
    do: %{
      "200" => %{
        "description" => "Installation-bound management response",
        "content" => json_content(Schemas.management_ref(definition))
      },
      "default" => error_response()
    }

  defp responses(:tenant_runtime_metrics),
    do: %{
      "200" => %{
        "description" => "Diagnostics for the exact verified tenant assignment",
        "content" => json_content(Schemas.management_ref("tenant_runtime_metrics"))
      },
      "default" => error_response()
    }

  defp responses(:stream) do
    %{
      "200" => %{
        "description" =>
          "Provider-compatible JSON or SSE response. SSE may begin with : keepalive comments, " <>
            "which commit HTTP 200 before content. Later failures use the dialect's terminal in-band error " <>
            "without a success terminator; retry/failover stops after the first content byte. See /conformance/v1/streaming-contract.json.",
        "headers" => gateway_response_headers(),
        "content" => %{
          "application/json" => %{"schema" => Schemas.ref("OpenObject")},
          "text/event-stream" => %{"schema" => %{"type" => "string"}}
        }
      },
      "default" => error_response()
    }
  end

  # The control MCP (Phantom, ADR-0281) answers a request as an event stream
  # carrying the JSON-RPC response, a notification with 202, and a protocol
  # error that maps to an HTTP status as JSON.
  defp responses(:mcp) do
    %{
      "200" => %{
        "description" =>
          "The JSON-RPC response as a text/event-stream `message` event (or JSON for an error).",
        "content" => %{
          "text/event-stream" => %{"schema" => %{"type" => "string"}},
          "application/json" => %{"schema" => Schemas.ref("OpenObject")}
        }
      },
      "202" => %{"description" => "A notification was accepted."},
      "default" => error_response()
    }
  end

  # `/metrics` is a text surface for scrapers, so its refusals are plain text
  # too, and never either JSON error shape.
  defp responses(:metrics),
    do: %{
      "200" => %{
        "description" => "Prometheus or OpenMetrics text",
        "content" => %{
          "text/plain" => %{"schema" => %{"type" => "string"}},
          "application/openmetrics-text" => %{"schema" => %{"type" => "string"}}
        }
      },
      "default" => %{
        "description" =>
          "Plain-text refusal: 401 for a missing or invalid configured token; 404 when disabled or a public peer is disallowed",
        "content" => %{"text/plain" => %{"schema" => %{"type" => "string"}}}
      }
    }

  defp responses(:otlp),
    do: %{
      "200" => %{
        "description" => "OTLP export response",
        "content" => %{
          "application/json" => %{"schema" => Schemas.ref("OpenObject")},
          "application/x-protobuf" => %{"schema" => %{"type" => "string", "format" => "binary"}}
        }
      },
      "default" => error_response()
    }

  defp responses(:created), do: success_with_default("201", "Created")
  defp responses(:accepted), do: success_with_default("202", "Accepted")

  defp responses(:routing_feedback),
    do: %{
      "200" => object_response("Duplicate of an already recorded idempotency key"),
      "202" => object_response("Recorded; matched to its decision when evaluated"),
      "default" => error_response()
    }

  defp responses(:annotation),
    do: %{
      "200" => object_response("Accepted duplicate"),
      "201" => object_response("Created"),
      "default" => error_response()
    }

  defp responses(:liveness),
    do: %{"200" => object_response("Process is alive; no dependency probes")}

  defp responses(:health),
    do: %{
      "200" => object_response("Healthy or ready"),
      "503" => object_response("Not ready, or draining before a stop")
    }

  defp responses(:subscription_usage),
    do: %{
      "200" => %{
        "description" =>
          "Version 1 quota pools. Empty data means no reachable subscription; null readings are unknown. At most one MiB; never truncated to a partial denominator.",
        "headers" => %{"Cache-Control" => header("private, no-store")},
        "content" => json_content(Schemas.ref("SubscriptionUsage"))
      },
      "default" => error_response()
    }

  defp responses(:models),
    do: %{
      "200" => %{
        "description" =>
          "Deterministically ordered model catalogue. Clients select by explicit id or ixway_default_for, never array position.",
        "headers" => gateway_response_headers(),
        "content" => json_content(Schemas.ref("ModelList"))
      },
      "default" => error_response()
    }

  defp responses(:typed),
    do: %{
      "200" =>
        Map.put(object_response("Typed answers and usage"), "headers", gateway_response_headers()),
      "default" => error_response()
    }

  defp responses(:embeddings),
    do: %{
      "200" =>
        Map.put(
          object_response(
            "Provider embeddings JSON, relayed byte-exact from an OpenAI Chat-dialect backend; never streamed"
          ),
          "headers",
          gateway_response_headers()
        ),
      "default" => error_response()
    }

  defp responses(:gemini),
    do: %{
      "200" =>
        Map.put(
          object_response("Gemini API JSON, relayed byte-exact or synthesized in Google's shape"),
          "headers",
          gateway_response_headers()
        ),
      "default" => error_response()
    }

  defp responses(:tokens),
    do: %{
      "200" =>
        Map.put(object_response("Provider token count"), "headers", gateway_response_headers()),
      "default" => error_response()
    }

  defp responses(:receipt),
    do: %{
      "200" => %{
        "description" => "Settled receipt; billed cost may remain unknown",
        "content" => json_content(Schemas.ref("RequestReceiptResponse"))
      },
      "202" =>
        Map.put(
          object_response("Pending or unavailable; signed receipt reference required"),
          "headers",
          %{"retry-after" => header("Retry after 1 second")}
        ),
      "404" => error_response(),
      "default" => error_response()
    }

  defp responses(:instance), do: %{"200" => object_response("Ixway instance descriptor")}
  defp responses(:openapi), do: %{"200" => object_response("OpenAPI 3.1 document")}
  defp responses(:list), do: success_with_default("200", "List response")
  defp responses(:object), do: success_with_default("200", "Successful response")

  defp success_with_default(status, description),
    do: %{status => object_response(description), "default" => error_response()}

  defp object_response(description),
    do: %{"description" => description, "content" => json_content(Schemas.ref("OpenObject"))}

  defp error_response,
    do: %{
      "description" => "Ixway error envelope",
      "content" => json_content(Schemas.ref("Error"))
    }

  # A provider-dialect route answers in its vendor's shape, which a harness
  # parses with the vendor's SDK; everything else answers ixway's envelope.
  defp error_schema(responses, path) do
    if MachineApi.dialect?(path),
      do: Map.new(responses, &provider_error/1),
      else: responses
  end

  defp provider_error({status, response}) do
    if response == error_response(),
      do:
        {status,
         %{
           "description" => "Provider-dialect error in the shape of the client's dialect",
           "content" => json_content(Schemas.ref("ProviderError"))
         }},
      else: {status, response}
  end

  defp json_content(schema), do: %{"application/json" => %{"schema" => schema}}

  defp gateway_response_headers do
    %{
      "x-ixway-receipt-url" => header("Key-owned asynchronous settlement receipt URL"),
      "x-ixway-receipt-token" =>
        header("Signed pending receipt reference; present with the same model key"),
      "x-ixway-request-id" => header("Canonical gateway ledger correlation ID"),
      "x-ixway-session-id" => header("Resolved session identity"),
      "x-ixway-resolved-model" => header("Concrete selected model"),
      "x-ixway-resolved-backend" => header("Concrete selected backend"),
      "x-ixway-policy" => header("Applied routing policy"),
      "x-ixway-resolution-reason" => header("Routing decision reason"),
      "x-ixway-decision-id" => header("Routing decision identity"),
      "retry-after" => header("Retry delay in seconds when applicable"),
      "x-ixway-budget-reset" =>
        header("On a budget refusal, when the key's budget window resets (ISO 8601, UTC)")
    }
  end

  defp header(description), do: %{"description" => description, "schema" => %{"type" => "string"}}
end
