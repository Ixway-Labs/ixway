defmodule IxwayWeb.APIReferenceLive do
  @moduledoc """
  The version-matched human reference for Ixway's public contracts.

  Every operation row is linkable (`#operation-<operationId>`) and opens
  onto its own entry in `/openapi.json` — parameters, request body and
  responses — so a reader can go from "which endpoint" to "what does it
  take and return" without downloading and searching the whole document.
  The guides the SDK READMEs point at are linked beside it. A guide the
  configuration guide covers links to that page under `/docs`, which matches
  this install's version; this page cannot serve the rest itself, so they link
  to the public documentation site, which can be ahead of this install.
  """

  use IxwayWeb, :live_view

  alias Ixway.ClientContract
  alias IxwayWeb.APIContract

  @guides_base "https://docs.ixway.ai/"

  # A page name links to the documentation site; `{:docs, path}` to the in-app
  # page that covers the guide. A function, not an attribute, so `Docs.url/1`
  # runs at runtime and the docs drift test still sees its literal id.
  defp guides do
    [
      {"api.html", "API and harness integration",
       "Discovery, sessions and subagents, routing profiles and strategies, feedback"},
      {"api-keys.html", "API keys and authority",
       "Inference and platform keys, custody, scopes and rotation"},
      {{:docs, Ixway.Docs.url("providers-and-models#adding-a-provider")}, "Managed routing setup",
       "Providers, routing profiles, client keys"},
      {"route-economics.html", "Route economics",
       "Quotes, route prices, receipts, compaction advice, the System One API"},
      {"routing-and-batches.html", "Economic routing and inference queues",
       "Priority waiting and durable batches"},
      {"execution-observability.html", "Execution observability",
       "OTLP traces, telemetry credentials, annotations"},
      {"metrics.html", "Metrics", "The /metrics exposition and OTLP push"}
    ]
    |> Enum.map(&guide/1)
  end

  @impl true
  def mount(_params, _session, socket) do
    groups = APIContract.operations() |> Enum.group_by(& &1.tag) |> Enum.sort()

    {:ok,
     socket
     |> assign(:page_title, "API Documentation")
     |> assign(:groups, groups)
     |> assign(:entries, APIContract.openapi()["paths"])
     |> assign(:guides, guides())
     |> assign(:client_contract, ClientContract.client())
     |> assign(:streaming_contract, ClientContract.streaming())}
  end

  defp guide({{:docs, _path}, _title, _about} = in_app), do: in_app
  defp guide({page, title, about}), do: {@guides_base <> page, title, about}

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      shell={assigns[:dashboard_shell]}
      jumon={assigns[:jumon]}
      tayori={assigns[:tayori]}
      flash={@flash}
      current_scope={@current_scope}
      active={:api_docs}
    >
      <.page_heading
        title="API Documentation"
        scope={"#{@groups |> Enum.map(fn {_tag, ops} -> length(ops) end) |> Enum.sum()} operations · #{length(@groups)} groups"}
        ask={%{page: "API Documentation"}}
        current_scope={@current_scope}
      >
        <:info label="About the API docs">
          Version-matched gateway, control-plane, and execution-telemetry contracts for this instance.
        </:info>
      </.page_heading>

      <div class="flex flex-wrap gap-2">
        <.link href={~p"/openapi.json"} class="btn btn-primary btn-sm">
          <.icon name="hero-arrow-down-tray" class="size-4" /> OpenAPI 3.1
        </.link>
        <.link href={~p"/.well-known/ixway"} class="btn btn-ghost btn-sm">
          Instance descriptor
        </.link>
        <.link href={~p"/conformance/v1"} class="btn btn-ghost btn-sm">
          Conformance v1
        </.link>
        <.link
          :if={IxwayWeb.AccessPolicy.discoverable?(IxwayWeb.HarnessLive, @current_scope)}
          id="api-docs-connect-harness"
          navigate={~p"/me/keys/connect"}
          class="btn btn-ghost btn-sm"
        >
          Connect a harness
        </.link>
      </div>

      <nav id="api-groups" aria-label="Operation groups" class="flex flex-wrap gap-2 text-sm">
        <.link
          :for={{tag, operations} <- @groups}
          href={"#" <> anchor_id(tag)}
          class="badge badge-ghost gap-1 py-3 hover:badge-primary"
        >
          {tag} <span class="text-base-content/60">{length(operations)}</span>
        </.link>
      </nav>

      <.panel
        title="Guides"
        subtitle="SDK README targets"
      >
        <ul id="api-guides" class="grid gap-3 px-4 pb-4 text-sm sm:grid-cols-2 xl:grid-cols-3">
          <li :for={{target, title, about} <- @guides}>
            <.link
              :if={match?({:docs, _}, target)}
              navigate={elem(target, 1)}
              class="link link-primary font-medium"
            >
              {title}
            </.link>
            <.link
              :if={is_binary(target)}
              href={target}
              class="link link-primary font-medium"
              target="_blank"
              rel="noopener"
            >
              {title}
            </.link>
            <p class="text-xs text-base-content/60">{about}</p>
          </li>
        </ul>
      </.panel>

      <div class="grid gap-4 lg:grid-cols-3">
        <.panel title="Model traffic" subtitle="Key — ixk_…">
          <p class="ix-panel-body text-sm">
            Send <code class="font-mono">x-ixway-key</code>, <code class="font-mono">x-api-key</code>, or a Bearer token. The same key can use
            Anthropic Messages, OpenAI Chat, and Responses-compatible catalogue entries.
          </p>
        </.panel>
        <.panel title="Execution telemetry" subtitle="Telemetry credential — ixt_…">
          <p class="ix-panel-body text-sm">
            Trace and annotation scopes are independent. Telemetry credentials cannot proxy model
            traffic or administer the gateway.
          </p>
        </.panel>
        <.panel title="Administration" subtitle="Platform key — ixa_…">
          <p id="api-admin-auth" class="ix-panel-body text-sm">
            Send a scoped platform key as a Bearer token under <code class="font-mono">/api/admin</code>. Its current capabilities, project scope
            and custodian authority bound each call. The deployment bearer
            <code class="font-mono">IXWAY_ADMIN_TOKEN</code> also works for operator maintenance.
            Inference keys cannot authenticate this API; platform keys cannot proxy model traffic.
          </p>
        </.panel>
      </div>

      <.panel
        title="Base URLs"
        subtitle="By dialect"
      >
        <:info label="About base URLs">
          The dialect chooses whether /v1 belongs in the client base URL. Ixway also normalizes
          bare and doubled <code class="font-mono">/v1</code> prefixes for compatibility;
          integrations should emit the canonical form.
        </:info>
        <div class="overflow-x-auto">
          <%!-- sort: none — reference material, shown in contract order --%>
          <%!-- drill: none — reference material; a dialect is not an entity with a page --%>
          <table class="table table-sm" id="api-dialects">
            <thead>
              <tr>
                <th>Dialect</th><th>Canonical path</th><th>Client base suffix</th><th>Stream</th>
              </tr>
            </thead>
            <tbody>
              <tr :for={{dialect, contract} <- @client_contract["ingress_dialects"]}>
                <td class="font-medium">{dialect}</td>
                <td><code class="font-mono">{contract["canonical_path"]}</code></td>
                <td><code class="font-mono">{empty_suffix(contract["base_url_suffix"])}</code></td>
                <td>{contract["streaming"]}</td>
              </tr>
            </tbody>
          </table>
        </div>
      </.panel>

      <section :for={{tag, operations} <- @groups} aria-labelledby={anchor_id(tag)}>
        <h2 id={anchor_id(tag)} class="mb-3 text-lg font-semibold">{tag}</h2>
        <div class="overflow-x-auto rounded-box border border-base-300 bg-base-100">
          <%!-- drill: none — reference material; an operation is a contract row, not traffic --%>
          <%!-- sort: none — reference material, shown in contract order --%>
          <table class="table table-sm">
            <thead>
              <tr>
                <th>Method</th><th>Path</th><th>Authentication</th><th>Purpose</th>
              </tr>
            </thead>
            <tbody>
              <tr :for={operation <- operations} id={"operation-#{operation.id}"}>
                <td class="align-top">
                  <span class={method_class(operation.method)}>{String.upcase(operation.method)}</span>
                </td>
                <td class="align-top">
                  <.link
                    href={"#operation-#{operation.id}"}
                    class="link link-hover font-mono text-xs"
                    title="Link to this operation"
                  >{operation.path}</.link>
                </td>
                <td class="align-top text-xs">{auth_label(operation.auth)}</td>
                <td class="align-top">
                  {operation.summary}
                  <details id={"operation-#{operation.id}-entry"} class="mt-1">
                    <summary class="cursor-pointer text-xs text-base-content/60">
                      OpenAPI entry · <code class="font-mono">{operation.id}</code>
                    </summary>
                    <pre
                      class="mt-2 max-h-96 overflow-auto rounded-box bg-base-200 p-3 text-xs"
                      phx-no-curly-interpolation
                    ><%= openapi_entry(@entries, operation) %></pre>
                  </details>
                </td>
              </tr>
            </tbody>
          </table>
        </div>
      </section>

      <div class="grid gap-4 xl:grid-cols-2">
        <.panel title="Routing disclosure" subtitle="Returned on gateway-owned model responses">
          <dl class="divide-y divide-base-300 text-sm">
            <div
              :for={{name, header} <- @client_contract["disclosure_headers"]}
              class="grid gap-1 px-4 py-2 sm:grid-cols-2"
            >
              <dt>{name}</dt><dd><code class="font-mono text-xs">{header}</code></dd>
            </div>
          </dl>
        </.panel>

        <.panel
          title="Streaming failure semantics"
          subtitle="Wire and ledger truth"
        >
          <ul class="list-disc space-y-2 px-8 pb-4 text-sm">
            <li :for={invariant <- @streaming_contract["invariants"]}>{invariant}</li>
          </ul>
        </.panel>
      </div>

      <.panel
        title="Provider schemas remain provider-owned"
        subtitle="Ixway documents its envelope"
      >
        <:info label="About provider schemas">
          Unknown request fields pass through on matching dialects, and translated requests use
          ReqLLM's current provider encoder. The OpenAPI operations therefore require a
          <code class="font-mono">model</code> and leave the remaining provider object open.
        </:info>
        <p class="px-4 pb-4 text-sm">
          Use the Anthropic or OpenAI schema for request fields and this reference for Ixway
          headers, authentication, discovery, retries, telemetry, and administration.
        </p>
      </.panel>
    </Layouts.app>
    """
  end

  defp empty_suffix(""), do: "(none)"
  defp empty_suffix(value), do: value
  defp anchor_id(tag), do: "api-" <> dom_slug(tag)

  defp auth_label(:none), do: "none"
  defp auth_label(:model), do: "key"
  defp auth_label(:telemetry), do: "telemetry credential"
  defp auth_label(:admin), do: "admin bearer"
  defp auth_label(:management), do: "management assertion"
  defp auth_label(:tenant_runtime), do: "tenant runtime assertion"
  defp auth_label(:management_bootstrap), do: "deployment bootstrap credential"
  defp auth_label(:metrics), do: "metrics policy"
  defp auth_label(:mcp), do: "MCP token"

  defp method_class(_method), do: "badge badge-ghost badge-sm font-mono"

  # The operation exactly as `/openapi.json` serves it. `$ref`s name entries
  # under `components.schemas` in the same document.
  defp openapi_entry(entries, operation) do
    entries
    |> get_in([operation.path, operation.method])
    |> Jason.encode!(pretty: true)
  end
end
