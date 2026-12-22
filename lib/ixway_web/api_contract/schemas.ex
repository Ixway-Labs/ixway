defmodule IxwayWeb.APIContract.Schemas do
  @moduledoc "OpenAPI request shapes and reusable component definitions for Ixway-owned fields."

  alias Ixway.Batches.RequestHeaders
  alias Ixway.Gateway.ModelCatalog
  alias Ixway.Observe.RoutingFeedback
  alias Ixway.Query.Spec
  alias IxwayWeb.ErrorEnvelope

  @doc "Resolves an operation’s request type to its OpenAPI schema or reference."
  @spec request_schema(type :: atom() | {:management, String.t()}) :: map()
  def request_schema(:quote) do
    %{
      "type" => "object",
      "required" => ["request"],
      "properties" => %{
        "request" => ref("OpenObject"),
        "dialect" => %{
          "type" => "string",
          "enum" => ~w(openai_chat anthropic responses system_one),
          "default" => "openai_chat"
        },
        "headers" => %{
          "type" => "object",
          "maxProperties" => 24,
          "additionalProperties" => %{
            "type" => "string",
            "description" => "At most 1024 bytes per value."
          },
          "description" =>
            "Routing headers only: x-ixway-* except key, quote, receipt-token and max-cost-usd; " <>
              "also anthropic-beta, anthropic-version, x-session-id, x-claude-code-session-id, session-id and thread-id."
        },
        "scope" => %{
          "type" => "string",
          "enum" => ~w(fixed_target bounded_targets),
          "default" => "fixed_target"
        },
        "max_cost_usd" => string()
      },
      "description" =>
        "At most 512 KiB encoded body. Send the returned token as x-ixway-quote on the identical request and routing headers. A hard cap requires cost.kind=upper_bound. Tickets reserve neither funds nor capacity."
    }
  end

  def request_schema(:system_one) do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => ~w(model state questions),
      "properties" => %{
        "model" => string(),
        "state" => %{"type" => ["string", "object", "array"]},
        "questions" => %{
          "type" => "object",
          "minProperties" => 1,
          "maxProperties" => 128,
          "additionalProperties" => ref("OpenObject")
        }
      }
    }
  end

  def request_schema(:advice) do
    %{
      "type" => "object",
      "required" => ~w(quote input_tokens after_input_tokens summary_cost_usd),
      "properties" =>
        Map.merge(
          Map.new(
            ~w(quote summary_cost_usd decision_cost_usd minimum_savings_usd),
            &{&1, string()}
          ),
          Map.new(
            ~w(input_tokens after_input_tokens expected_output_tokens),
            &{&1, %{"type" => "integer", "minimum" => 0, "maximum" => 10_000_000}}
          )
        )
    }
  end

  def request_schema(:provider), do: ref("ProviderRequest")

  def request_schema(:query) do
    %{
      "type" => "object",
      "required" => ["from"],
      "additionalProperties" => false,
      "description" =>
        "Send the spec directly, without a wrapper. GET /api/admin/query/describe " <>
          "lists entities, fields, filters, aggregations and limits permitted by this bearer. " <>
          "Server time-window and row caps still apply. This API accepts no raw SQL.",
      "properties" => %{
        "from" => string(),
        "time_range" => ref("OpenObject"),
        "where" => ref("OpenObject"),
        "group_by" => %{"type" => "array", "items" => %{"type" => ["string", "object"]}},
        "aggregate" => %{"type" => "array", "items" => ref("OpenObject")},
        "order_by" => %{"type" => "array", "items" => ref("OpenObject")},
        "limit" => %{
          "anyOf" => [
            %{"type" => "integer", "minimum" => 1},
            %{"type" => "string", "pattern" => "^[1-9][0-9]*$"}
          ]
        },
        "offset" => %{"type" => "integer", "minimum" => 0, "maximum" => 10_000},
        "shape" => enum(Enum.map(Spec.shapes(), &Atom.to_string/1)),
        "bins" => %{
          "type" => ["integer", "string"],
          "description" => "Histogram bins, 1 to 200; default 20."
        },
        "time_field" => string(),
        "unit_depth" => %{
          "type" => ["integer", "string"],
          "description" => "Org-unit grouping depth, 1 to 16; only count and sum aggregates."
        }
      },
      "examples" => [
        %{
          "from" => "requests",
          "time_range" => %{"last" => "7d"},
          "aggregate" => [%{"count" => true}],
          "shape" => "stat"
        }
      ]
    }
  end

  def request_schema(:routing_feedback) do
    %{
      "type" => "object",
      "required" => ~w(decision_id outcome),
      "properties" => %{
        "decision_id" => uuid(),
        "outcome" => enum(RoutingFeedback.outcomes()),
        "source" => Map.put(enum(RoutingFeedback.sources()), "default", "human"),
        "label" => feedback_text(128),
        "comment" => feedback_text(2048),
        "idempotency_key" => feedback_text(128)
      },
      "description" =>
        "Matched asynchronously by decision_id and authenticated model key. " <>
          "Optional idempotency_key deduplicates within that key. Limited to 60 reports per UTC minute, or the key's lower RPM limit."
    }
  end

  def request_schema(:allocation_fence) do
    %{"type" => "object", "required" => ["owner"], "properties" => %{"owner" => string()}}
  end

  def request_schema(:allocation_release) do
    %{
      "type" => "object",
      "required" => ~w(owner revision upstream_stopped evidence),
      "properties" => %{
        "owner" => string(),
        "revision" => %{"type" => "integer"},
        "upstream_stopped" => %{"const" => true},
        "evidence" => %{
          "type" => "string",
          "maxLength" => 2048,
          "description" =>
            "10 to 2048 bytes attesting that the VM and its provider work have stopped."
        }
      },
      "description" =>
        "Use the current fenced owner's revision from the allocation read. Actor identity comes from authentication."
    }
  end

  def request_schema(:batch) do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => ["idempotency_key", "requests"],
      "properties" => %{
        "idempotency_key" => %{"type" => "string", "minLength" => 1, "maxLength" => 128},
        "name" => %{
          "type" => "string",
          "minLength" => 1,
          "maxLength" => 128,
          "description" =>
            "Optional job name, up to 128 UTF-8 bytes. Visible to authorized metadata readers; omit sensitive content."
        },
        "expires_in_seconds" => %{
          "type" => "integer",
          "minimum" => 1,
          "maximum" => 86_400,
          "default" => 86_400
        },
        "execution" => %{
          "type" => "object",
          "additionalProperties" => false,
          "required" => ~w(mode backend),
          "properties" => %{"mode" => %{"const" => "native"}, "backend" => string()},
          "description" =>
            "Explicit operator-enabled native provider execution. Requires an unrestricted direct-model key; profiles, subscriptions and per-item constraints are refused. Omit for gateway execution."
        },
        "queue" => %{
          "type" => "object",
          "additionalProperties" => false,
          "required" => ~w(min_items max_wait_seconds),
          "properties" => %{
            "min_items" => %{"type" => "integer", "minimum" => 2, "maximum" => 100},
            "max_wait_seconds" => %{"type" => "integer", "minimum" => 1, "maximum" => 300}
          },
          "description" =>
            "Opt-in collection across compatible submissions on this key. Gateway execution only; all members must share path, model and constraint headers. Wait must be less than expires_in_seconds. Seals at target count or oldest deadline, then ordinary routing and capacity apply. Omit for immediate eligibility."
        },
        "requests" => %{
          "type" => "array",
          "minItems" => 1,
          "maxItems" => 100,
          "items" => %{
            "type" => "object",
            "additionalProperties" => false,
            "required" => ["custom_id", "path", "body"],
            "properties" => %{
              "custom_id" => %{"type" => "string", "minLength" => 1, "maxLength" => 128},
              "headers" => batch_headers_schema(),
              "path" => %{
                "type" => "string",
                "enum" => ~w(/v1/messages /v1/chat/completions /v1/responses)
              },
              "body" => %{
                "type" => "object",
                "required" => ["model"],
                "additionalProperties" => true,
                "properties" => %{
                  "model" => %{"type" => "string", "minLength" => 1},
                  "stream" => %{"const" => false},
                  "background" => %{"const" => false}
                }
              }
            }
          }
        }
      },
      "description" =>
        "At most 1 MiB encoded submission. Unique custom_id values. Seven-day encrypted retention; original key reauthenticated at execution."
    }
  end

  def request_schema(:management_bootstrap), do: management_ref("bootstrap_request")
  def request_schema({:management, definition}), do: management_ref(definition)
  def request_schema(:object), do: ref("OpenObject")
  def request_schema(:virtual_key), do: ref("VirtualKeyInput")
  def request_schema(:virtual_key_update), do: ref("VirtualKeyUpdateInput")
  def request_schema(:harness_bundle), do: ref("HarnessBundleInput")
  def request_schema(:telemetry_credential), do: ref("TelemetryCredentialInput")
  def request_schema(:project), do: ref("ProjectInput")
  def request_schema(:project_update), do: ref("ProjectUpdateInput")
  def request_schema(:price), do: ref("PriceInput")
  def request_schema(:webhook), do: ref("WebhookInput")
  def request_schema(:setting), do: ref("SettingInput")
  def request_schema(:setting_reset), do: ref("SettingResetInput")
  def request_schema(:operator_secret), do: ref("OperatorSecretInput")
  def request_schema(:operator_operation), do: ref("OperatorOperationInput")
  def request_schema(:outcome), do: ref("OutcomeInput")
  def request_schema(:feedback), do: ref("FeedbackInput")
  def request_schema(:artifact), do: ref("ArtifactInput")

  defp feedback_text(bytes),
    do: %{
      "type" => ["string", "null"],
      "description" => "At most #{bytes} bytes; overlong values are refused."
    }

  defp batch_headers_schema do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => Map.new(RequestHeaders.names(), &{&1, request_header_schema(&1)})
    }
  end

  @doc "Describes the accepted values of a gateway control header."
  @spec request_header_schema(name :: String.t()) :: map()
  def request_header_schema("x-ixway-capability"), do: enum(~w(light standard frontier))
  def request_header_schema("x-ixway-residency"), do: enum(~w(any local_only))
  def request_header_schema("x-ixway-priority"), do: enum(~w(interactive critical batch low))

  def request_header_schema("x-ixway-latency-slo-ms"),
    do: %{"type" => "string", "pattern" => "^[1-9][0-9]*$"}

  def request_header_schema(_name),
    do: %{"type" => "string", "minLength" => 1, "maxLength" => 1024}

  @doc "References a schema within this document."
  @spec ref(name :: String.t()) :: map()
  def ref(name), do: %{"$ref" => "#/components/schemas/#{name}"}

  @doc "References a definition in the published management contract."
  @spec management_ref(name :: String.t()) :: map()
  def management_ref(name),
    do: %{"$ref" => "/conformance/v1/management-contract.json#/$defs/#{name}"}

  @doc "Collects reusable schemas and security schemes for the OpenAPI document."
  @spec components() :: map()
  def components do
    %{
      "securitySchemes" => %{
        "IxwayKey" => api_key("x-ixway-key", "Virtual model key"),
        "CompatibleAPIKey" => api_key("x-api-key", "SDK-compatible virtual model key"),
        "ModelBearer" => bearer("Virtual model key as Bearer token"),
        "TelemetryKey" => api_key("x-ixway-telemetry-key", "Project telemetry credential"),
        "TelemetryBearer" => bearer("Project telemetry credential as Bearer token"),
        "AdminBearer" =>
          bearer(
            "Scoped platform key (ixa_) with current action/project/custodian authority, or trusted deployment IXWAY_ADMIN_TOKEN. Inference keys (ixk_) cannot authenticate this API."
          ),
        "MetricsBearer" => bearer("Configured metrics read token"),
        "MCPBearer" =>
          bearer(
            "Personal MCP token (ixm_) or, when enabled, an OAuth access token for /api/mcp, acting within the holder's current access and the credential's granted scopes."
          ),
        "ManagementBootstrap" =>
          bearer(
            "Single-use deployment bootstrap credential; expires after one hour. TLS required."
          ),
        "ManagementAssertion" =>
          bearer(
            "ES256 service assertion scoped to the exact installation, authority epoch, placement generation and operation. At most 60 seconds. TLS required; admin and browser credentials grant no access."
          )
          |> Map.put("bearerFormat", "JWT"),
        "TenantRuntimeAssertion" =>
          bearer(
            "Service assertion verified by the trusted composition for runtime:read on this tenant's destination, storage era, authority epoch, placement and boot. TLS required. Availability depends on shared ingress and a current tenant sample."
          )
      },
      "schemas" => schemas()
    }
  end

  defp api_key(name, description),
    do: %{"type" => "apiKey", "in" => "header", "name" => name, "description" => description}

  defp bearer(description),
    do: %{
      "type" => "http",
      "scheme" => "bearer",
      "bearerFormat" => "opaque",
      "description" => description
    }

  defp schemas do
    %{
      "OpenObject" => %{"type" => "object", "additionalProperties" => true},
      "SubscriptionUsage" => subscription_usage_schema(),
      "RequestReceiptResponse" => %{
        "type" => "object",
        "required" => ["data"],
        "properties" => %{
          "data" => %{
            "type" => "object",
            "description" =>
              "Key-owned settled receipt. Subscription rows may include api_equivalent. " <>
                "cost.state is known, estimated, unknown or partial; a partial amount is a " <>
                "floor (tokens and metered fees), never a total, and an estimated amount is " <>
                "the operator's pricing policy pricing an undeclared request at an API " <>
                "catalogue rate, never an invoice.",
            "properties" => %{"api_equivalent" => ref("SubscriptionApiEquivalent")},
            "additionalProperties" => true
          }
        }
      },
      "SubscriptionApiEquivalent" => %{
        "type" => "object",
        "description" =>
          "Illustrative token-only API list-price comparison for a subscription request, recalculated from the installed catalog on receipt read. Never a billed subscription cost or saving.",
        "required" =>
          ~w(state amount currency basis billed reference_provider reference_source reason excludes),
        "properties" => %{
          "state" => enum(~w(estimated unknown)),
          "amount" => %{"type" => ["string", "null"]},
          "currency" => %{"const" => "USD"},
          "basis" => %{"const" => "api_catalog_token_equivalent"},
          "billed" => %{"const" => false},
          "reference_provider" => %{"type" => ["string", "null"]},
          "reference_source" => %{"type" => ["string", "null"]},
          "reason" => %{"type" => ["string", "null"]},
          "excludes" => %{"type" => "array", "items" => string()}
        }
      },
      "ProviderRequest" => %{
        "type" => "object",
        "required" => ["model"],
        "properties" => %{"model" => %{"type" => "string"}, "stream" => %{"type" => "boolean"}},
        "additionalProperties" => true
      },
      "Error" => %{
        "type" => "object",
        "required" => ["error"],
        "additionalProperties" => false,
        "description" =>
          "The error envelope every Ixway-owned endpoint answers with. The HTTP status " <>
            "follows error.type: each published type has exactly one, listed in " <>
            "x-ixway-status-by-type. Branch on error.type; show error.message to a person.",
        "x-ixway-status-by-type" => ErrorEnvelope.statuses(),
        "properties" => %{
          "error" => %{
            "type" => "object",
            "required" => ["type", "message"],
            "additionalProperties" => false,
            "properties" => %{
              "type" => %{
                "type" => "string",
                "pattern" => "^[a-z][a-z0-9_]*$",
                "description" =>
                  "Stable snake_case code, such as unauthorized, not_found, " <>
                    "invalid_request, conflict or rate_limit_error. It does not change once " <>
                    "published."
              },
              "message" => %{
                "type" => "string",
                "description" =>
                  "What was refused and what to do about it, written for a person. It may " <>
                    "gain detail between releases; do not parse it."
              },
              "details" => %{
                "type" => "object",
                "additionalProperties" => true,
                "description" => "Optional structured context; absent when there is none.",
                "properties" => %{
                  "fields" => %{
                    "type" => "object",
                    "description" => "Per-field validation messages, by field name.",
                    "additionalProperties" => %{"type" => "array", "items" => string()}
                  }
                }
              }
            }
          }
        }
      },
      "ProviderError" => %{
        "type" => "object",
        "additionalProperties" => true,
        "description" =>
          "An error in the shape of the dialect the client spoke: Anthropic's " <>
            "{type: error, error: {type, message}, request_id} on Messages routes, or " <>
            "OpenAI's {error: {message, type, param, code}} elsewhere. Upstream error " <>
            "bytes are relayed when a provider answered."
      },
      "ModelList" => %{
        "type" => "object",
        "required" => ["object", "data"],
        "properties" => %{
          "object" => %{"const" => "list"},
          "data" => %{"type" => "array", "items" => ref("Model")},
          "has_more" => %{"type" => "boolean"},
          "ixway_client" => ref("ClientPolicy")
        }
      },
      "ClientPolicy" => %{
        "type" => "object",
        "properties" => %{
          "schema_version" => string(),
          "access" => enum(~w(profiles proxy)),
          "allowed_profiles" => %{"type" => ["array", "null"], "items" => string()},
          "limits" => %{
            "type" => "object",
            "description" =>
              "The key's per-minute limits in fixed UTC-minute windows; null is no limit. " <>
                "A refusal answers 429 with retry-after set to the seconds left in the minute.",
            "properties" => %{
              "requests_per_minute" => %{"type" => ["integer", "null"]},
              "tokens_per_minute" => %{"type" => ["integer", "null"]},
              "window" => %{"const" => "utc_minute"}
            }
          },
          "default_profile" => %{
            "type" => ["object", "null"],
            "properties" => %{
              "id" => %{"type" => ["string", "null"]},
              "source" =>
                enum(
                  ~w(key_default_intent principal_default_intent unit_default_intent project_default_intent)
                ),
              "status" => enum(~w(available unavailable)),
              "applies_to" => %{"const" => "unmapped_non_alias_models"}
            }
          },
          "batches" => %{
            "type" => "object",
            "properties" => %{
              "enabled" => %{"type" => "boolean"},
              "scheduling_enabled" => %{"type" => "boolean"},
              "submit_url" => string(),
              "native_execution" => %{
                "type" => "object",
                "properties" => %{
                  "configured" => %{"type" => "boolean"},
                  "key_policy_eligible" => %{"type" => "boolean"},
                  "restriction" => %{"const" => "operator_enabled_direct_models_only"}
                }
              }
            }
          }
        }
      },
      "RoutingProfile" => %{
        "type" => "object",
        "properties" => %{
          "capability" => enum(~w(light standard frontier)),
          "latency" => %{"type" => ["string", "null"]},
          "residency" => enum(~w(any local_only)),
          "latency_slo_ms" => %{"type" => ["integer", "null"], "minimum" => 1},
          "max_cost_per_mtok" => %{"type" => ["string", "null"]},
          "mode" => enum(~w(shadow enforce)),
          "session_pinning" => %{"type" => "boolean"},
          "requested_tier" => enum(~w(floor hint)),
          "routing" => %{
            "type" => "object",
            "properties" => %{
              "kind" => string(),
              "objective" => string(),
              "quota_window" => %{"type" => ["string", "null"]}
            }
          }
        }
      },
      "Model" => %{
        "type" => "object",
        "required" => [
          "id",
          "ixway_model_kind",
          "ixway_ingress_dialects",
          "ixway_recommended",
          "ixway_default_for",
          "ixway_resilience",
          "ixway_capabilities"
        ],
        "properties" => %{
          "id" => %{"type" => "string"},
          "display_name" => %{"type" => "string"},
          "owned_by" => %{"type" => "string"},
          "ixway_model_kind" => %{"type" => "string", "enum" => ~w(intent alias concrete)},
          "ixway_ingress_dialects" => %{
            "type" => "array",
            "items" => %{"type" => "string", "enum" => ModelCatalog.addressable_dialects()}
          },
          "ixway_recommended" => %{
            "type" => "boolean",
            "description" =>
              "True only when the operator explicitly selected this alias or intent for at least one ingress dialect."
          },
          "ixway_default_for" => %{
            "type" => "array",
            "items" => %{"type" => "string", "enum" => ModelCatalog.ingress_dialects()},
            "description" => "Ingress dialects for which this entry is the explicit default."
          },
          "ixway_provider" =>
            nullable_string(
              "Explicit logical provider used for routing, pricing, and accounting; null for legacy dialect-only backends."
            ),
          "ixway_transport_provider" =>
            nullable_string("ReqLLM-compatible transport selected for cross-dialect egress."),
          "ixway_wire_dialect" =>
            nullable_string(
              "Raw backend dialect eligible for byte-faithful matching-dialect passthrough."
            ),
          "max_input_tokens" =>
            token_limit(
              "Context window, in tokens. A multi-target entry publishes the smallest ceiling among its resolvable targets, because the entry may route to any of them. Absent — never null — when no target resolves to a provider model declaring one."
            ),
          "max_tokens" =>
            token_limit(
              "Maximum output tokens. Same minimum-across-targets rule and same absence rule as `max_input_tokens`."
            ),
          "ixway_release_date" => %{
            "type" => "string",
            "format" => "date",
            "description" =>
              "Underlying model release date (YYYY-MM-DD), on concrete IDs only. Absent when any eligible target has an unknown date or eligible targets disagree. Independent of created and created_at."
          },
          "ixway_reasoning_effort" => %{
            "type" => "array",
            "items" => %{"type" => "string"},
            "minItems" => 1,
            "description" =>
              "Values accepted as `reasoning_effort`, ordered least to most effort, as the routed target's provider catalogue declares them. A multi-target entry publishes the intersection across its resolvable targets, because the entry may route to any of them. Absent — never empty — when no target resolves to a provider model declaring a vocabulary; `ixway_capabilities.thinking` is what separates unsupported from unknown. Advisory: the gateway forwards a client's `reasoning_effort` whether or not it appears here, and the upstream remains the authority."
          },
          "ixway_fast_modes" => %{
            "type" => "object",
            "properties" => %{
              "fast" => %{"type" => "string"},
              "ultrafast" => %{"type" => "string"}
            },
            "additionalProperties" => false,
            "minProperties" => 1,
            "description" =>
              "Logical faster-service modes mapped to service_tier wire values. Published only when every eligible target, including conditional fallbacks, declares the same mapping. Absent for unknown or unsupported targets. Describes model capability, not account entitlement; upstream admission remains authoritative."
          },
          "ixway_resilience" => ref("Resilience"),
          "ixway_capabilities" => %{
            "type" => "object",
            "additionalProperties" => ref("Capability")
          },
          "ixway_intent" => ref("RoutingProfile")
        }
      },
      "Resilience" => %{
        "type" => "object",
        "properties" => %{
          "pre_first_byte_failover_possible" => %{"type" => "boolean"},
          "mid_stream_failover" => %{"const" => false}
        }
      },
      "Capability" => %{
        "type" => "object",
        "properties" => %{
          "status" => %{"type" => "string", "enum" => ~w(supported unsupported partial unknown)},
          "provenance" => %{
            "type" => "array",
            "items" => %{"type" => "string", "enum" => ~w(verified declared unknown)}
          }
        }
      },
      "VirtualKeyInput" =>
        credential_properties()
        |> Map.merge(%{"name" => string(), "project_id" => uuid()})
        |> object_schema()
        |> Map.put("required", ["name"]),
      "VirtualKeyUpdateInput" =>
        credential_properties()
        |> Map.drop(["custody_kind", "owner_user_id", "application_id"])
        |> Map.merge(%{"status" => enum(~w(active revoked))})
        |> revisioned_schema(),
      "HarnessBundleInput" => %{
        "type" => "object",
        "required" => ~w(name project_id dialect base_url),
        "properties" => %{
          "name" => string(),
          "project_id" => uuid(),
          "dialect" => enum(ModelCatalog.ingress_dialects()),
          "login" => %{
            "type" => "string",
            "enum" => ~w(gateway client),
            "default" => "gateway",
            "description" =>
              "Who signs in to the provider. `gateway` (the default) uses a credential the gateway holds and requires `model`; `client` mints a plain proxy key for a harness that sends its own login, and ignores `model`."
          },
          "model" => %{
            "type" => "string",
            "description" => "Required when `login` is `gateway`: a model this new key can use."
          },
          "allowed_intents" => %{
            "type" => "array",
            "items" => string(),
            "description" =>
              "Additional authorized profiles, including the selected default. Selecting a profile defaults this list to that profile only."
          },
          "base_url" => %{"type" => "string", "format" => "uri"},
          "custody_kind" => custody_kind(),
          "service_custodian_user_id" => service_custodian()
        },
        "additionalProperties" => false
      },
      "TelemetryCredentialInput" =>
        object_schema(%{
          "name" => string(),
          "scopes" => %{"type" => "array", "items" => enum(~w(traces annotations))},
          "custody_kind" => custody_kind(),
          "service_custodian_user_id" => service_custodian(),
          "expires_at" => credential_expiry()
        })
        |> Map.put("required", ["name"]),
      "ProjectInput" =>
        project_properties() |> object_schema() |> Map.put("required", ~w(slug name)),
      "ProjectUpdateInput" => project_properties() |> revisioned_schema(),
      "PriceInput" =>
        object_schema(%{
          "pattern" => string(),
          "usage_type" => string(),
          "usd_per_million" => string(),
          "provenance" => string(),
          "source_ref" => string(),
          "backend_id" => string()
        }),
      "WebhookInput" =>
        object_schema(%{
          "name" => string(),
          "url" => %{"type" => "string", "format" => "uri"},
          "thresholds" => %{"type" => "array", "items" => number()},
          "secret_env" => string()
        }),
      "SettingInput" => %{
        "type" => "object",
        "required" => ~w(value revision),
        "properties" => %{"value" => %{}, "revision" => setting_revision()},
        "additionalProperties" => false
      },
      "SettingResetInput" => %{
        "type" => "object",
        "required" => ["revision"],
        "properties" => %{"revision" => setting_revision()},
        "additionalProperties" => false
      },
      "OperatorSecretInput" => %{
        "type" => "object",
        "required" => ~w(name purpose credential),
        "properties" => %{
          "name" => string(),
          "purpose" => enum(~w(provider export webhook)),
          "credential" => %{
            "type" => "string",
            "writeOnly" => true,
            "description" => "Accepted once; never returned or stored in plaintext."
          }
        },
        "additionalProperties" => false
      },
      "OperatorOperationInput" => %{
        "type" => "object",
        "required" => ["kind"],
        "properties" => %{
          "kind" => string(),
          "params" => ref("OpenObject")
        },
        "additionalProperties" => false
      },
      "OutcomeInput" =>
        annotation_schema(
          ~w(trace_id name value eligible source_kind rubric_name rubric_version idempotency_key)
        )
        |> put_in(["properties", "value"], %{
          "type" => ~w(boolean number string object array),
          "description" =>
            "Text is truncated to 4096 bytes; objects and lists must encode to at most 16384 bytes."
        })
        |> put_in(["properties", "eligible"], %{"type" => "boolean"})
        |> update_in(
          ["properties"],
          &Map.merge(&1, %{
            "unit" => nullable_string("Optional outcome unit"),
            "evidence_ref" => nullable_string("Optional evidence reference")
          })
        ),
      "FeedbackInput" =>
        annotation_schema(~w(trace_id name source_kind idempotency_key))
        |> update_in(
          ["properties"],
          &Map.merge(&1, %{
            "span_id" => telemetry_id(16, true),
            "score" => %{
              "type" => ["number", "string", "null"],
              "description" => "Optional numeric score or decimal string."
            },
            "label" => nullable_string("Optional label"),
            "comment" => nullable_string("Optional comment"),
            "rubric_version" => nullable_string("Optional rubric version")
          })
        ),
      "ArtifactInput" =>
        annotation_schema(~w(trace_id name kind idempotency_key))
        |> update_in(
          ["properties"],
          &Map.merge(&1, %{
            "span_id" => telemetry_id(16, true),
            "uri" => nullable_string("Optional artifact reference; content is not uploaded"),
            "content_sha256" => %{"type" => ["string", "null"], "pattern" => "^[0-9a-fA-F]{64}$"},
            "metadata" => %{
              "type" => ["object", "null"],
              "additionalProperties" => true,
              "description" =>
                "Optional metadata, at most 16384 bytes encoded; defaults to an empty object."
            }
          })
        )
    }
  end

  defp credential_properties do
    %{
      "custody_kind" => custody_kind(),
      "owner_user_id" =>
        Map.put(
          uuid(),
          "description",
          "Immutable person association for an inference key. Defaults to the authenticated human; another active inference-entitled person in this project requires project administration. Named platform credentials cannot issue personal keys."
        ),
      "application_id" =>
        Map.put(
          uuid(),
          "description",
          "Immutable application association for a service inference key. The application must belong to this project and service_custodian_user_id must identify its approved active human custodian."
        ),
      "service_custodian_user_id" => service_custodian(),
      "expires_at" => %{
        "type" => ["string", "null"],
        "format" => "date-time",
        "description" =>
          "UTC expiry bounded by project lifetime policy; omitted or blank uses the finite project default. Explicit null selects no automatic expiry and requires human project configuration authority. Current custody, project grants and other policy limits still apply."
      },
      "budget_usd" => %{
        "type" => ["string", "null"],
        "description" =>
          "Positive USD soft budget, paired with budget_window and bounded by project policy."
      },
      "budget_window" => %{
        "type" => ["string", "null"],
        "enum" => ["daily", "weekly", "monthly", nil]
      },
      "rpm_limit" =>
        token_limit(
          "Positive requests per minute; personal and service limits cannot exceed project policy."
        ),
      "tpm_limit" =>
        token_limit(
          "Positive tokens per minute; personal and service limits cannot exceed project policy."
        ),
      "raw_capture" => %{"type" => "boolean"},
      "role" => %{
        "type" => ["string", "null"],
        "enum" => ["extraction", "classification", "ask", "routing", nil],
        "description" =>
          "Internal inference purpose; requires global operator_manage authority. Project administrators cannot mint internal roles."
      },
      "intent_mapping_patterns" => %{"type" => "array", "items" => string()},
      "default_intent" => %{"type" => ["string", "null"]},
      "allowed_intents" => allowed_intents()
    }
  end

  defp project_properties do
    %{
      "slug" => string(),
      "name" => string(),
      "status" => enum(~w(active disabled)),
      "content_tier" => enum(~w(persistent time_boxed ephemeral metadata_only)),
      "content_days" => integer(),
      "max_batch_bytes" => integer(),
      "max_spans_per_batch" => integer(),
      "max_attribute_bytes" => integer(),
      "spans_per_second" => integer(),
      "detail_sample_rate" => number(),
      "content_sample_rate" => number(),
      "tail_keep_errors" => %{"type" => "boolean"},
      "tail_keep_slow_ms" => integer(),
      "credential_max_days" => %{
        "type" => ["integer", "null"],
        "minimum" => 1,
        "maximum" => 365,
        "description" =>
          "Maximum personal/service key lifetime in days. The built-in Default project permits null for no ceiling. Other projects start at 30."
      },
      "credential_rpm_limit" => project_limit("requests", 60),
      "credential_tpm_limit" => project_limit("tokens", 100_000),
      "credential_budget_usd" => %{
        "type" => ["string", "null"],
        "description" => "Optional positive USD ceiling, paired with credential_budget_window."
      },
      "credential_budget_window" => %{
        "type" => ["string", "null"],
        "enum" => ["daily", "weekly", "monthly", nil]
      },
      "credential_allowed_intents" => allowed_intents()
    }
  end

  defp revisioned_schema(properties) do
    properties
    |> Map.merge(%{"revision" => edit_revision(), "expected_version" => edit_revision()})
    |> object_schema()
    |> Map.put("anyOf", [%{"required" => ["revision"]}, %{"required" => ["expected_version"]}])
  end

  defp edit_revision,
    do: %{
      "type" => "integer",
      "minimum" => 1,
      "description" =>
        "The current revision returned by the list/create/update response. Missing or stale revisions return 409."
    }

  defp setting_revision,
    do: %{
      "type" => "integer",
      "minimum" => 0,
      "description" =>
        "Revision returned by GET /api/admin/settings, including reset tombstones; zero only when no stored revision exists. Missing or stale revisions return 409."
    }

  defp custody_kind,
    do: %{
      "type" => "string",
      "enum" => ~w(personal service system),
      "description" =>
        "Personal ownership defaults to the authenticated human. Approved service custody requires project administration and an active custodian. System custody is reserved for the deployment operator; custody and project are immutable after issuance."
    }

  defp service_custodian,
    do:
      Map.put(
        uuid(),
        "description",
        "Required for service custody: an active human with current credential-issue authority in this project. Replacement requires project administration."
      )

  defp credential_expiry,
    do: %{
      "type" => "string",
      "format" => "date-time",
      "description" =>
        "UTC credential expiry bounded by project lifetime policy; an omitted value uses that policy's ceiling."
    }

  defp allowed_intents,
    do: %{
      "type" => ["array", "null"],
      "items" => string(),
      "description" =>
        "Routing profile allowlist, bounded by project policy. Null has no profile restriction; an empty list denies routing profiles. This does not restrict every concrete provider/model route."
    }

  defp object_schema(properties),
    do: %{"type" => "object", "properties" => properties, "additionalProperties" => false}

  defp annotation_schema(required) do
    properties =
      Map.new(required, &{&1, string()})
      |> Map.put("trace_id", telemetry_id(32, false))
      |> Map.put("observed_at", %{
        "type" => "string",
        "format" => "date-time",
        "description" => "Optional ISO 8601 timestamp; defaults to receipt time."
      })

    properties =
      if "source_kind" in required,
        do:
          Map.put(
            properties,
            "source_kind",
            enum(~w(human deterministic business_system model_judge ixway_inferred))
          ),
        else: properties

    %{
      "type" => "object",
      "required" => required,
      "properties" => properties,
      "additionalProperties" => true
    }
  end

  defp telemetry_id(length, nullable),
    do: %{
      "type" => if(nullable, do: ["string", "null"], else: "string"),
      "pattern" => "^[0-9a-fA-F]{#{length}}$",
      "description" => "Hexadecimal ID; must not be all zero."
    }

  @doc "Describes an unconstrained string field."
  @spec string() :: map()
  def string, do: %{"type" => "string"}
  @doc "Describes a string field carrying a UUID."
  @spec uuid() :: map()
  def uuid, do: %{"type" => "string", "format" => "uuid"}
  defp integer, do: %{"type" => "integer"}

  defp subscription_usage_schema do
    timestamp = %{"type" => ["string", "null"], "format" => "date-time"}

    text = %{
      "type" => "string",
      "minLength" => 1,
      "maxLength" => 128,
      "pattern" => "^[^\\u0000-\\u001f\\u007f]+$",
      "description" => "At most 128 UTF-8 bytes; no control characters."
    }

    label = %{
      text
      | "maxLength" => 80,
        "description" => "At most 80 UTF-8 bytes; no control characters."
    }

    account =
      closed_object(%{
        "id" => text,
        "remaining_percent" => %{"type" => ["number", "null"], "minimum" => 0, "maximum" => 100},
        "observed_at" => timestamp,
        "expires_at" => timestamp,
        "resets_at" => timestamp
      })

    window =
      closed_object(%{
        "id" => text,
        "label" => label,
        "duration_seconds" => %{"type" => "integer", "minimum" => 1, "maximum" => 31_622_400},
        "accounts" => %{"type" => "array", "maxItems" => 1_000, "items" => account}
      })

    pool =
      closed_object(%{
        "id" => text,
        "provider" => text,
        "subscription_type" => text,
        "plan" => text,
        "label" => label,
        "account_count" => %{"type" => "integer", "minimum" => 1, "maximum" => 1_000},
        "windows" => %{"type" => "array", "maxItems" => 32, "items" => window}
      })

    closed_object(%{
      "schema_version" => %{"type" => "integer", "const" => 1},
      "data" => %{"type" => "array", "maxItems" => 100, "items" => pool}
    })
    |> Map.put(
      "description",
      "IDs are unique within their pool/window scope. Each window contains every reachable unique owner, including exhausted owners and null missing readings. Percentages are measured allowance fractions, never credits, tokens, prices or scheduler weights. Provider observations expire after 120 seconds; a reset does not imply refill. See docs/subscription-usage.md."
    )
  end

  defp closed_object(properties),
    do: %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => properties |> Map.keys() |> Enum.sort(),
      "properties" => properties
    }

  defp number, do: %{"type" => "number"}
  defp enum(values), do: %{"type" => "string", "enum" => values}

  defp nullable_string(description),
    do: %{"type" => ["string", "null"], "description" => description}

  # Not nullable, and not in `required`: the catalogue omits a limit it cannot
  # look up rather than publishing null, because null is a claim that the
  # limit was checked and is unknown.
  defp project_limit(unit, default) do
    %{
      "type" => ["integer", "null"],
      "minimum" => 1,
      "description" =>
        "Personal/service #{unit} per minute. The built-in Default project permits null for no ceiling. Other projects start at #{default}."
    }
  end

  defp token_limit(description),
    do: %{"type" => "integer", "minimum" => 1, "description" => description}
end
