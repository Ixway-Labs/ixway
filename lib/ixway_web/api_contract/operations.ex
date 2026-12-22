defmodule IxwayWeb.APIContract.Operations do
  @moduledoc "The versioned operation inventory shared by the human and OpenAPI references."

  @operations [
    %{
      method: "get",
      path: "/internal/management/v1/runtime/metrics",
      id: "runtimeMetrics",
      tag: "Management",
      summary:
        "Read a fresh bounded workload window with runtime:read; missing probes remain unavailable",
      auth: :management,
      request: nil,
      response: {:management, "runtime_metrics"}
    },
    %{
      method: "get",
      path: "/internal/management/v2/runtime/metrics",
      id: "scopedRuntimeMetrics",
      tag: "Management",
      summary: "Read bounded boot and database diagnostic samples with runtime:read",
      auth: :management,
      request: nil,
      response: {:management, "scoped_runtime_metrics"}
    },
    %{
      method: "get",
      path: "/internal/management/v2/runtime/metrics/tenant",
      id: "tenantRuntimeMetrics",
      tag: "Management",
      summary: "Read the latest diagnostics under a verified shared-runtime tenant assignment",
      auth: :tenant_runtime,
      request: nil,
      response: :tenant_runtime_metrics
    },
    %{
      method: "get",
      path: "/internal/management/v1/runtime",
      id: "runtimeLifecycle",
      tag: "Management",
      summary: "Read this node's incarnation and pre-stop status with runtime:read",
      auth: :management,
      request: nil,
      response: {:management, "runtime_status"}
    },
    %{
      method: "get",
      path: "/internal/management/v1/runtime/durability",
      id: "runtimeObservationDurability",
      tag: "Management",
      summary:
        "Read this boot's scoped observation durability without inferring financial settlement",
      auth: :management,
      request: nil,
      response: {:management, "runtime_durability"}
    },
    %{
      method: "post",
      path: "/internal/management/v1/runtime/drain",
      id: "drainRuntime",
      tag: "Management",
      summary: "Commit incarnation-bound pre-stop intent with runtime:write; poll for completion",
      auth: :management,
      request: {:management, "runtime_drain_request"},
      response: {:management, "runtime_drain_result"}
    },
    %{
      method: "get",
      path: "/conformance/v1/management-contract.json",
      id: "managementContract",
      tag: "Discovery",
      summary: "Versioned single-installation management contract",
      auth: :none,
      request: nil,
      response: :object
    },
    %{
      method: "get",
      path: "/internal/management/v1/usage/receipts",
      id: "usageReceipts",
      tag: "Management",
      summary: "Collect durable payload-free usage receipts and optional local policy state",
      auth: :management,
      request: nil,
      response: {:management, "usage_receipts"}
    },
    %{
      method: "post",
      path: "/internal/management/v1/usage/acknowledge",
      id: "acknowledgeUsage",
      tag: "Management",
      summary: "Acknowledge exact receipt IDs and digests",
      auth: :management,
      request: {:management, "usage_acknowledge"},
      response: {:management, "usage_result"}
    },
    %{
      method: "post",
      path: "/internal/management/v1/usage/control",
      id: "controlUsage",
      tag: "Management",
      summary: "Persist an optional deployment-owned usage policy command",
      auth: :management,
      request: {:management, "usage_control"},
      response: {:management, "usage_control_result"}
    },
    %{
      method: "get",
      path: "/internal/management/v1/capabilities",
      id: "managementCapabilities",
      tag: "Management",
      summary: "Discover installation identity and supported management capabilities over TLS",
      auth: :management,
      request: nil,
      response: {:management, "capabilities"}
    },
    %{
      method: "post",
      path: "/internal/management/v1/bootstrap",
      id: "bindManagementTrust",
      tag: "Management",
      summary: "Bind deployment-provided management trust once over TLS",
      auth: :management_bootstrap,
      request: :management_bootstrap,
      response: {:management, "bootstrap_result"}
    },
    %{
      method: "post",
      path: "/internal/management/v1/directory/bind",
      id: "bindExternalIdentity",
      tag: "Management",
      summary: "Bind a pre-authorized external identity to this installation",
      auth: :management,
      request: {:management, "directory_bind_request"},
      response: {:management, "directory_result"}
    },
    %{
      method: "post",
      path: "/internal/management/v1/directory/policy",
      id: "configureFederatedSessionPolicy",
      tag: "Management",
      summary: "Set this installation's revisioned federated connection policy",
      auth: :management,
      request: {:management, "identity_policy_request"},
      response: {:management, "identity_policy_result"}
    },
    %{
      method: "get",
      path: "/internal/management/v1/authority/challenge",
      id: "managedAuthorityChallenge",
      tag: "Management",
      summary: "Obtain this node's single-use authority-renewal challenge",
      auth: :management,
      request: nil,
      response: {:management, "authority_challenge"}
    },
    %{
      method: "post",
      path: "/internal/management/v1/authority",
      id: "publishManagedAuthority",
      tag: "Management",
      summary: "Publish a complete, challenge-bound eligibility snapshot for this node",
      auth: :management,
      request: {:management, "authority_request"},
      response: {:management, "authority_result"}
    },
    %{
      method: "post",
      path: "/internal/management/v1/authority/manifests/pages",
      id: "stageManagedAuthorityManifest",
      tag: "Management",
      summary: "Stage one immutable page without granting authority",
      auth: :management,
      request: {:management, "authority_manifest_page"},
      response: {:management, "authority_manifest_stage_result"}
    },
    %{
      method: "post",
      path: "/internal/management/v1/authority/manifests/discard",
      id: "discardManagedAuthorityManifest",
      tag: "Management",
      summary: "Discard cached projection bytes while retaining operation receipts",
      auth: :management,
      request: {:management, "authority_manifest_discard"},
      response: {:management, "authority_manifest_discard_result"}
    },
    %{
      method: "post",
      path: "/internal/management/v1/authority/manifests/publish",
      id: "publishManagedAuthorityManifest",
      tag: "Management",
      summary: "Publish a fresh node-bound lease using a complete manifest",
      auth: :management,
      request: {:management, "authority_manifest_request"},
      response: {:management, "authority_result"}
    },
    %{
      method: "post",
      path: "/internal/management/v1/directory/revoke",
      id: "revokeExternalIdentity",
      tag: "Management",
      summary: "Permanently revoke an external identity and expire its browser sessions",
      auth: :management,
      request: {:management, "directory_revoke_request"},
      response: {:management, "directory_result"}
    },
    %{
      method: "get",
      path: "/internal/management/v1/operations/{id}",
      id: "managementOperation",
      tag: "Management",
      summary: "Reconcile durable receipts for this installation and service caller over TLS",
      auth: :management,
      request: nil,
      response: {:management, "operation_result"}
    },
    %{
      method: "get",
      path: "/v1/ixway/subscription-usage",
      id: "getSubscriptionUsage",
      tag: "Subscriptions",
      summary: "Read key-scoped subscription quota pools without inference or refresh",
      auth: :model,
      request: nil,
      response: :subscription_usage
    },
    %{
      method: "post",
      path: "/v1/ixway/quotes",
      id: "quoteRoute",
      tag: "Economics",
      summary: "Quote an exact key and pending request for up to 30 seconds",
      auth: :model,
      request: :quote,
      response: :object
    },
    %{
      method: "get",
      path: "/v1/ixway/requests/{id}",
      id: "getRequestReceipt",
      tag: "Economics",
      summary: "Reconcile a request owned by this model key; 202 means pending or unavailable",
      auth: :model,
      request: nil,
      response: :receipt
    },
    %{
      method: "post",
      path: "/v1/ixway/compaction-advice",
      id: "adviseCompaction",
      tag: "Economics",
      summary: "Estimate compaction savings within a valid quote; the client owns execution",
      auth: :model,
      request: :advice,
      response: :object
    },
    %{
      method: "get",
      path: "/v1/ixway/system-one/models",
      id: "listSystemOneModels",
      tag: "System One",
      summary: "Discover explicitly authorized typed models and route prices",
      auth: :model,
      request: nil,
      response: :list
    },
    %{
      method: "post",
      path: "/v1/systemone",
      id: "evaluateSystemOne",
      tag: "System One",
      summary: "Unary typed inference with Noul, Choice and Score questions",
      auth: :model,
      request: :system_one,
      response: :typed
    },
    %{
      method: "get",
      path: "/conformance/v1/economics-contract.json",
      id: "economicsContract",
      tag: "Discovery",
      summary: "Versioned route economics and typed inference contract",
      auth: :none,
      request: nil,
      response: :object
    },
    %{
      method: "get",
      path: "/api/admin/subscriptions",
      id: "listSubscriptionAllowances",
      tag: "Admin",
      summary: "List subscription policy, quota and credential-bound observation identity",
      auth: :admin,
      request: nil,
      response: :list
    },
    %{
      method: "put",
      path: "/api/admin/subscriptions/{id}/quota",
      id: "observeSubscriptionQuota",
      tag: "Admin",
      summary: "Submit identity and a bounded normalized quota observation",
      auth: :admin,
      request: :object,
      response: :object
    },
    %{
      method: "patch",
      path: "/api/admin/codex-accounts/{id}",
      id: "updateCodexAccountPolicy",
      tag: "Admin",
      summary: "Change exact model/key scope and declared subscription economics",
      auth: :admin,
      request: :object,
      response: :object
    },
    %{
      method: "get",
      path: "/api/admin/codex-accounts",
      id: "listCodexAccounts",
      tag: "Admin",
      summary: "List managed Codex account metadata, never tokens",
      auth: :admin,
      request: nil,
      response: :list
    },
    %{
      method: "post",
      path: "/api/admin/codex-accounts",
      id: "importCodexAccount",
      tag: "Admin",
      summary: "Import an explicitly owned Codex login and scoped policy",
      auth: :admin,
      request: :object,
      response: :object
    },
    %{
      method: "put",
      path: "/api/admin/codex-accounts/{id}",
      id: "reimportCodexAccount",
      tag: "Admin",
      summary: "Replace credentials for the same Codex account identity",
      auth: :admin,
      request: :object,
      response: :object
    },
    %{
      method: "post",
      path: "/api/admin/codex-accounts/{id}/{action}",
      id: "changeCodexAccount",
      tag: "Admin",
      summary:
        "Pause, resume, locally revoke, or reconnect a Codex account without changing its policy",
      auth: :admin,
      request: :codex_transition,
      response: :object
    },
    %{
      method: "post",
      path: "/v1/ixway/batches",
      id: "createInferenceBatch",
      tag: "Batches",
      summary: "Submit encrypted, key-owned asynchronous inference (opt-in)",
      auth: :model,
      request: :batch,
      response: :accepted
    },
    %{
      method: "get",
      path: "/v1/ixway/batches/{id}",
      id: "getInferenceBatch",
      tag: "Batches",
      summary: "Read batch status and item metadata",
      auth: :model,
      request: nil,
      response: :object
    },
    %{
      method: "get",
      path: "/v1/ixway/batches/{id}/results/{custom_id}",
      id: "getInferenceBatchResult",
      tag: "Batches",
      summary: "Read one owned inference result",
      auth: :model,
      request: nil,
      response: :object
    },
    %{
      method: "post",
      path: "/v1/ixway/batches/{id}/cancel",
      id: "cancelInferenceBatch",
      tag: "Batches",
      summary: "Cancel pending work; running provider cancellation is best effort",
      auth: :model,
      request: nil,
      response: :object
    },
    %{
      method: "get",
      path: "/.well-known/ixway",
      id: "getIxwayInstance",
      tag: "Discovery",
      summary: "Discover this Ixway instance",
      auth: :none,
      request: nil,
      response: :instance
    },
    %{
      method: "get",
      path: "/openapi.json",
      id: "getOpenAPI",
      tag: "Discovery",
      summary: "Download the version-matched OpenAPI document",
      auth: :none,
      request: nil,
      response: :openapi
    },
    %{
      method: "get",
      path: "/conformance/v1",
      id: "getConformanceManifest",
      tag: "Discovery",
      summary: "List the v1 client conformance artifacts",
      auth: :none,
      request: nil,
      response: :object
    },
    %{
      method: "get",
      path: "/conformance/v1/client-contract.json",
      id: "getClientContract",
      tag: "Discovery",
      summary: "Download stable client headers and endpoint names",
      auth: :none,
      request: nil,
      response: :object
    },
    %{
      method: "get",
      path: "/conformance/v1/streaming-contract.json",
      id: "getStreamingContract",
      tag: "Discovery",
      summary: "Download cross-dialect streaming invariants",
      auth: :none,
      request: nil,
      response: :object
    },
    %{
      method: "get",
      path: "/healthz",
      id: "getLiveness",
      tag: "Operations",
      summary: "Check process liveness without dependency probes",
      auth: :none,
      request: nil,
      response: :liveness
    },
    %{
      method: "get",
      path: "/readyz",
      id: "getReadiness",
      tag: "Operations",
      summary: "Check inference readiness or application setup availability",
      auth: :none,
      request: nil,
      response: :health
    },
    %{
      method: "get",
      path: "/v1/models",
      id: "listModels",
      tag: "Gateway",
      summary: "List intents, aliases, and concrete models",
      auth: :model,
      request: nil,
      response: :models
    },
    %{
      method: "post",
      path: "/v1/messages",
      id: "createAnthropicMessage",
      tag: "Gateway",
      summary: "Proxy an Anthropic Messages request",
      auth: :model,
      request: :provider,
      response: :stream
    },
    %{
      method: "post",
      path: "/v1/messages/count_tokens",
      id: "countAnthropicTokens",
      tag: "Gateway",
      summary: "Count tokens through a compatible Anthropic backend",
      auth: :model,
      request: :provider,
      response: :tokens
    },
    %{
      method: "post",
      path: "/v1/chat/completions",
      id: "createChatCompletion",
      tag: "Gateway",
      summary: "Proxy an OpenAI Chat Completions request",
      auth: :model,
      request: :provider,
      response: :stream
    },
    %{
      method: "post",
      path: "/v1/completions",
      id: "createCompletion",
      tag: "Gateway",
      summary: "Proxy a legacy text completion without cross-dialect translation",
      auth: :model,
      request: :provider,
      response: :stream
    },
    %{
      method: "post",
      path: "/v1beta/models/{model}:generateContent",
      id: "geminiGenerateContent",
      tag: "Gateway",
      summary:
        "Proxy a Gemini API generateContent request; the key may be sent as x-goog-api-key or ?key=",
      auth: :model,
      request: :provider,
      response: :gemini
    },
    %{
      method: "post",
      path: "/v1beta/models/{model}:streamGenerateContent",
      id: "geminiStreamGenerateContent",
      tag: "Gateway",
      summary:
        "Proxy a streamed Gemini API request: SSE with alt=sse, otherwise one JSON array (passthrough only)",
      auth: :model,
      request: :provider,
      response: :stream
    },
    %{
      method: "post",
      path: "/v1beta/models/{model}:countTokens",
      id: "geminiCountTokens",
      tag: "Gateway",
      summary: "Count tokens through a Gemini API backend",
      auth: :model,
      request: :provider,
      response: :tokens
    },
    %{
      method: "get",
      path: "/v1beta/models",
      id: "geminiListModels",
      tag: "Gateway",
      summary: "List the models this key may use, in the Gemini API's shape",
      auth: :model,
      request: nil,
      response: :gemini
    },
    %{
      method: "get",
      path: "/v1beta/models/{model}",
      id: "geminiGetModel",
      tag: "Gateway",
      summary: "Describe one model this key may use, in the Gemini API's shape",
      auth: :model,
      request: nil,
      response: :gemini
    },
    %{
      method: "post",
      path: "/v1/embeddings",
      id: "createEmbedding",
      tag: "Gateway",
      summary: "Proxy an OpenAI embeddings request without cross-dialect translation",
      auth: :model,
      request: :provider,
      response: :embeddings
    },
    %{
      method: "post",
      path: "/v1/responses",
      id: "createResponse",
      tag: "Gateway",
      summary: "Proxy an OpenAI Responses request",
      auth: :model,
      request: :provider,
      response: :stream
    },
    %{
      method: "post",
      path: "/v1/traces",
      id: "exportTraces",
      tag: "Execution telemetry",
      summary: "Ingest an OTLP ExportTraceServiceRequest",
      auth: :telemetry,
      request: :otlp,
      response: :otlp
    },
    %{
      method: "post",
      path: "/v1/logs",
      id: "exportLogs",
      tag: "Execution telemetry",
      summary: "Ingest an OTLP ExportLogsServiceRequest (Codex tool outcomes only)",
      auth: :telemetry,
      request: :otlp,
      response: :otlp
    },
    %{
      method: "post",
      path: "/mcp",
      id: "retrieveShapedOriginal",
      tag: "Retrieval",
      summary: "Retrieve an original that compression shortened (optional channel)",
      auth: :model,
      request: :object,
      response: :object
    },
    %{
      method: "post",
      path: "/api/mcp",
      id: "controlMcp",
      tag: "Control MCP",
      summary: "Send one MCP JSON-RPC message to the control server (Streamable HTTP, POST only)",
      auth: :mcp,
      request: :object,
      response: :mcp
    },
    %{
      method: "get",
      path: "/metrics",
      id: "getMetrics",
      tag: "Operations",
      summary: "Read Prometheus or OpenMetrics exposition",
      auth: :metrics,
      request: nil,
      response: :metrics
    },
    %{
      method: "get",
      path: "/api/admin/keys",
      id: "listVirtualKeys",
      tag: "Admin",
      summary: "List virtual model keys without plaintext tokens",
      auth: :admin,
      request: nil,
      response: :list
    },
    %{
      method: "post",
      path: "/api/admin/keys",
      id: "createVirtualKey",
      tag: "Admin",
      summary: "Mint a virtual model key; token is returned once",
      auth: :admin,
      request: :virtual_key,
      response: :created
    },
    %{
      method: "post",
      path: "/api/admin/harness-bundles",
      id: "createHarnessBundle",
      tag: "Admin",
      summary: "Atomically mint model and telemetry credentials with harness configuration",
      auth: :admin,
      request: :harness_bundle,
      response: :created
    },
    %{
      method: "patch",
      path: "/api/admin/keys/{name}",
      id: "updateVirtualKey",
      tag: "Admin",
      summary: "Update a virtual key",
      auth: :admin,
      request: :virtual_key_update,
      response: :object
    },
    %{
      method: "delete",
      path: "/api/admin/keys/{name}",
      id: "revokeVirtualKey",
      tag: "Admin",
      summary: "Revoke a virtual key without deleting ledger identity",
      auth: :admin,
      request: nil,
      response: :object
    },
    %{
      method: "post",
      path: "/api/admin/pricing",
      id: "createPrice",
      tag: "Admin",
      summary: "Declare an effective-dated price",
      auth: :admin,
      request: :price,
      response: :created
    },
    %{
      method: "post",
      path: "/api/admin/webhooks",
      id: "createWebhook",
      tag: "Admin",
      summary: "Create a threshold webhook",
      auth: :admin,
      request: :webhook,
      response: :created
    },
    %{
      method: "get",
      path: "/api/admin/settings",
      id: "listSettings",
      tag: "Admin",
      summary: "List layered runtime settings",
      auth: :admin,
      request: nil,
      response: :list
    },
    %{
      method: "put",
      path: "/api/admin/settings/{key}",
      id: "updateSetting",
      tag: "Admin",
      summary: "Set one runtime setting",
      auth: :admin,
      request: :setting,
      response: :object
    },
    %{
      method: "delete",
      path: "/api/admin/settings/{key}",
      id: "resetSetting",
      tag: "Admin",
      summary: "Remove the stored layer so environment or compiled configuration wins",
      auth: :admin,
      request: :setting_reset,
      response: :object
    },
    %{
      method: "get",
      path: "/api/admin/secrets",
      id: "listOperatorSecrets",
      tag: "Admin",
      summary: "List encrypted credential references without plaintext or fingerprints",
      auth: :admin,
      request: nil,
      response: :list
    },
    %{
      method: "post",
      path: "/api/admin/secrets",
      id: "putOperatorSecret",
      tag: "Admin",
      summary: "Create or replace an encrypted credential; plaintext is accepted once",
      auth: :admin,
      request: :operator_secret,
      response: :created
    },
    %{
      method: "delete",
      path: "/api/admin/secrets/{name}",
      id: "deleteOperatorSecret",
      tag: "Admin",
      summary: "Delete an unreferenced encrypted credential",
      auth: :admin,
      request: nil,
      response: :object
    },
    %{
      method: "get",
      path: "/api/admin/operations",
      id: "listOperatorOperations",
      tag: "Admin",
      summary: "List durable allowlisted operation runs",
      auth: :admin,
      request: nil,
      response: :list
    },
    %{
      method: "post",
      path: "/api/admin/operations",
      id: "createOperatorOperation",
      tag: "Admin",
      summary: "Queue a typed allowlisted operation",
      auth: :admin,
      request: :operator_operation,
      response: :accepted
    },
    %{
      method: "delete",
      path: "/api/admin/operations/{operation_id}",
      id: "cancelOperatorOperation",
      tag: "Admin",
      summary: "Cancel queued work or reconcile a stopped maintenance worker",
      auth: :admin,
      request: nil,
      response: :object
    },
    %{
      method: "get",
      path: "/api/admin/projects",
      id: "listProjects",
      tag: "Admin",
      summary: "List telemetry projects",
      auth: :admin,
      request: nil,
      response: :list
    },
    %{
      method: "post",
      path: "/api/admin/projects",
      id: "createProject",
      tag: "Admin",
      summary: "Create a telemetry project",
      auth: :admin,
      request: :project,
      response: :created
    },
    %{
      method: "patch",
      path: "/api/admin/projects/{project_id}",
      id: "updateProject",
      tag: "Admin",
      summary: "Update project controls and credential policy at the current revision",
      auth: :admin,
      request: :project_update,
      response: :object
    },
    %{
      method: "get",
      path: "/api/admin/projects/{project_id}/telemetry-credentials",
      id: "listTelemetryCredentials",
      tag: "Admin",
      summary: "List project telemetry credentials without tokens",
      auth: :admin,
      request: nil,
      response: :list
    },
    %{
      method: "post",
      path: "/api/admin/projects/{project_id}/telemetry-credentials",
      id: "createTelemetryCredential",
      tag: "Admin",
      summary: "Mint a scoped telemetry credential; token is returned once",
      auth: :admin,
      request: :telemetry_credential,
      response: :created
    },
    %{
      method: "delete",
      path: "/api/admin/projects/{project_id}/telemetry-credentials/{credential_id}",
      id: "revokeTelemetryCredential",
      tag: "Admin",
      summary: "Revoke a project telemetry credential",
      auth: :admin,
      request: nil,
      response: :object
    },
    %{
      method: "post",
      path: "/v1/ixway/feedback",
      id: "recordRoutingFeedback",
      tag: "Routing",
      summary:
        "Record an outcome against a routing decision; 202 when recorded, 200 for a repeated idempotency key",
      auth: :model,
      request: :routing_feedback,
      response: :routing_feedback
    },
    %{
      method: "get",
      path: "/api/admin/routing/allocations/{backend}",
      id: "getBackendAllocation",
      tag: "Routing control",
      summary: "Read a backend's allocation fence and quarantine state",
      auth: :admin,
      request: nil,
      response: :object
    },
    %{
      method: "post",
      path: "/api/admin/routing/allocations/{backend}/fence",
      id: "fenceBackendAllocation",
      tag: "Routing control",
      summary:
        "Permanently fence a backend incarnation owned by the named owner; 409 when already fenced, 404 for an unknown owner",
      auth: :admin,
      request: :allocation_fence,
      response: :object
    },
    %{
      method: "post",
      path: "/api/admin/routing/allocations/{backend}/release",
      id: "releaseBackendAllocation",
      tag: "Routing control",
      summary:
        "Release a quarantined allocation with attested evidence that the upstream stopped; 409 when the fence has moved on, 422 without the attestation",
      auth: :admin,
      request: :allocation_release,
      response: :object
    },
    %{
      method: "get",
      path: "/api/admin/query/describe",
      id: "describeQueryModel",
      tag: "Query",
      summary: "Describe the published query model: entities, fields, operators and limits",
      auth: :admin,
      request: nil,
      response: :object
    },
    %{
      method: "post",
      path: "/api/admin/query",
      id: "runQuery",
      tag: "Query",
      summary:
        "Run a query spec over the observation plane; 422 names each problem, 429 when a query is already in flight",
      auth: :admin,
      request: :query,
      response: :object
    },
    %{
      method: "get",
      path: "/api/admin/billing/{scope_id}",
      id: "listBillingDocuments",
      tag: "Billing",
      summary: "List billing documents for a scope with their state",
      auth: :admin,
      request: nil,
      response: :list
    },
    %{
      method: "post",
      path: "/api/admin/billing/{scope_id}",
      id: "proposeBillingDocument",
      tag: "Billing",
      summary: "Propose a billing document of a kind for a scope",
      auth: :admin,
      request: :object,
      response: :created
    },
    %{
      method: "post",
      path: "/api/admin/billing/{scope_id}/preview",
      id: "previewBillingStatement",
      tag: "Billing",
      summary: "Preview a savings statement for a scope without recording it",
      auth: :admin,
      request: :object,
      response: :object
    },
    %{
      method: "get",
      path: "/api/admin/billing/{scope_id}/{id}",
      id: "getBillingDocument",
      tag: "Billing",
      summary: "Read a billing document with its governance events",
      auth: :admin,
      request: nil,
      response: :object
    },
    %{
      method: "post",
      path: "/api/admin/billing/{scope_id}/{id}/transition",
      id: "transitionBillingDocument",
      tag: "Billing",
      summary:
        "Move a billing document through its workflow at a stated revision; 409 on a stale revision",
      auth: :admin,
      request: :object,
      response: :object
    },
    %{
      method: "get",
      path: "/api/admin/org/tree",
      id: "getOrgTree",
      tag: "Organization",
      summary: "Read the org unit tree",
      auth: :admin,
      request: nil,
      response: :list
    },
    %{
      method: "get",
      path: "/api/admin/org/principals",
      id: "listPrincipals",
      tag: "Organization",
      summary: "List people and agents with their unit and bound identities",
      auth: :admin,
      request: nil,
      response: :list
    },
    %{
      method: "post",
      path: "/api/admin/org/principals",
      id: "createPrincipal",
      tag: "Organization",
      summary: "Create a person, agent or service principal",
      auth: :admin,
      request: :object,
      response: :created
    },
    %{
      method: "patch",
      path: "/api/admin/org/principals/{principal_id}",
      id: "updatePrincipal",
      tag: "Organization",
      summary: "Update a principal; retire by setting its status, never delete",
      auth: :admin,
      request: :object,
      response: :object
    },
    %{
      method: "get",
      path: "/api/admin/org/units",
      id: "listOrgUnits",
      tag: "Organization",
      summary: "List org units",
      auth: :admin,
      request: nil,
      response: :list
    },
    %{
      method: "post",
      path: "/api/admin/org/units",
      id: "createOrgUnit",
      tag: "Organization",
      summary: "Create an org unit",
      auth: :admin,
      request: :object,
      response: :created
    },
    %{
      method: "patch",
      path: "/api/admin/org/units/{unit_id}",
      id: "updateOrgUnit",
      tag: "Organization",
      summary: "Update an org unit, including its default routing profile; retire by status",
      auth: :admin,
      request: :object,
      response: :object
    },
    %{
      method: "get",
      path: "/api/admin/org/principals/{principal_id}/memberships",
      id: "listMemberships",
      tag: "Organization",
      summary: "List a principal's unit memberships, current and ended",
      auth: :admin,
      request: nil,
      response: :list
    },
    %{
      method: "post",
      path: "/api/admin/org/memberships",
      id: "createMembership",
      tag: "Organization",
      summary: "Place a principal in a unit",
      auth: :admin,
      request: :object,
      response: :created
    },
    %{
      method: "delete",
      path: "/api/admin/org/memberships/{membership_id}",
      id: "endMembership",
      tag: "Organization",
      summary: "End a membership; the row is kept so history resolves as it did",
      auth: :admin,
      request: nil,
      response: :object
    },
    %{
      method: "get",
      path: "/api/admin/org/identities",
      id: "listIdentities",
      tag: "Organization",
      summary: "List identity bindings, optionally for one principal_id",
      auth: :admin,
      request: nil,
      response: :list
    },
    %{
      method: "post",
      path: "/api/admin/org/identities",
      id: "claimIdentity",
      tag: "Organization",
      summary: "Bind a client-asserted identity to a principal",
      auth: :admin,
      request: :object,
      response: :created
    },
    %{
      method: "delete",
      path: "/api/admin/org/identities/{identity_id}",
      id: "releaseIdentity",
      tag: "Organization",
      summary: "End an identity binding; the row is kept",
      auth: :admin,
      request: nil,
      response: :object
    },
    %{
      method: "post",
      path: "/api/admin/org/enterprise-posture",
      id: "applyEnterprisePosture",
      tag: "Organization",
      summary:
        "Apply the enterprise privacy preset: a minimum group size of ten and no per-person narratives",
      auth: :admin,
      request: nil,
      response: :object
    },
    %{
      method: "post",
      path: "/api/telemetry/outcomes",
      id: "recordOutcome",
      tag: "Execution telemetry",
      summary: "Append a named execution outcome",
      auth: :telemetry,
      request: :outcome,
      response: :annotation
    },
    %{
      method: "post",
      path: "/api/telemetry/feedback",
      id: "recordFeedback",
      tag: "Execution telemetry",
      summary: "Append named feedback",
      auth: :telemetry,
      request: :feedback,
      response: :annotation
    },
    %{
      method: "post",
      path: "/api/telemetry/artifacts",
      id: "recordArtifact",
      tag: "Execution telemetry",
      summary: "Append artifact metadata without uploading content",
      auth: :telemetry,
      request: :artifact,
      response: :annotation
    }
  ]

  @doc "Lists the operations in reference order, including their wire schemas and credentials."
  @spec all() :: [map()]
  def all, do: @operations
end
