defmodule Ixway.MCP.Toolsets.AdminSetup do
  @moduledoc """
  The control MCP's Tier 0 admin reads (ADR-0281 decision 5): readiness,
  redacted settings, the gateway inventory, routing explanations, routing
  profiles, judges, experiments and prices in full
  (`Ixway.MCP.Toolsets.AdminSetup.ConfigReaders`), the change log and the
  configuration guide. Every tool needs the `admin:read` grant
  scope, writes nothing and returns no secret value (decision 6).

  ## Authority

  The caller's scope is a person's without a browser session, so every
  sensitive action (each Configure action, `credential_issue`,
  `project_configure`, `secret_manage`, `operator_manage`) is refused by
  `Ixway.Access.allowed?/3`. Configure itself admits *reading* an area on
  the role alone, so a lapsed sign-in keeps a page readable; the readers
  here follow that same rule through
  `Ixway.MCP.Toolsets.AdminSetup.Reach`, and never through an action that
  needs assurance.

  So `required_action` is set only where a non-sensitive action is the
  honest gate (`operator_read` for the gateway inventory, `self_read` for
  the guide). Where the gate is a Configure area or an Access tab, it is
  `nil` and the tool's own reader decides, as `Ixway.MCP.Tool` allows: a
  sensitive action there would be refused to every token, or, checked by
  project population, admitted where the page would not be. This toolset
  also checks the grant scope and `required_action` itself on every call.

  ## Project-limited tokens

  The organization-wide readers (`@org_wide`: readiness, settings, the
  provider and model inventory, routing profiles, subscription pools,
  judges, experiments and prices) are listed and callable only by a token
  with every project (`all_projects`). Their data is not any one project's,
  so a project limit could not narrow it. A project-limited token keeps the
  readers that narrow to its projects (projects, keys, routing explanations
  and the change log) and the guide.

  Project populations are narrowed by `Ixway.MCP.Grant.narrow/2`. Results
  pass through `Ixway.MCP.Toolsets.AdminSetup.Disclosure` and are at most
  40 KB encoded; lists page by `offset` and `limit`.

  ## Not offered

  A provider check (`Ixway.Operator.Connections.check_provider/1`) takes a
  new connection's fields, credential included, and model discovery calls
  the provider with the stored credential. The first would put a key in
  the transcript and the second reaches outside the installation. A key is
  pasted on Ixway's own page instead (`request_credential_entry`), and a
  provider is added by a plan the person approves
  (`Ixway.MCP.Toolsets.AdminPlan`).
  """

  @behaviour Ixway.MCP.Toolset

  alias Ixway.Access
  alias Ixway.Ask.Tools, as: AskTools
  alias Ixway.AskConfiguration
  alias Ixway.MCP.{Context, Grant, Tool}
  alias Ixway.MCP.Toolsets.AdminSetup.{ConfigReaders, Disclosure, PoolReaders, Readers}
  alias Ixway.MCP.Toolsets.Support

  @annotations %{"readOnlyHint" => true, "destructiveHint" => false, "openWorldHint" => false}
  @page_max 50
  @docs_query_chars 200
  @uuid ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/

  @org_wide ~w(setup_status get_settings list_providers list_models list_routing_profiles
               list_subscription_pools list_judges list_experiments list_prices)

  @impl true
  def tools do
    [
      setup_status(),
      get_settings(),
      list_providers(),
      list_models(),
      list_projects(),
      list_keys(),
      explain_routing(),
      list_routing_profiles(),
      list_subscription_pools(),
      list_judges(),
      list_experiments(),
      list_prices(),
      recent_changes(),
      search_docs()
    ]
  end

  @impl true
  def visible?(%Tool{name: name}, %Context{grant: grant}), do: in_reach?(name, grant)

  defp in_reach?(name, %Grant{project_ids: :all}) when is_binary(name), do: true
  defp in_reach?(name, _grant), do: name not in @org_wide

  @impl true
  def call(name, args, %Context{} = context) when is_map(args) do
    with {:ok, tool} <- tool(name),
         :ok <- granted(tool, context),
         {:ok, args} <- validate(name, args) do
      Access.pass(fn -> run(name, args, context) end)
      |> case do
        {:ok, result} -> Disclosure.finish(result)
        {:error, message} -> {:error, message}
      end
    end
  end

  def call(_name, _args, _context), do: {:error, "Arguments must be a JSON object."}

  defp tool(name) do
    case Enum.find(tools(), &(&1.name == name)) do
      nil -> {:error, "Unknown tool."}
      tool -> {:ok, tool}
    end
  end

  defp granted(
         %Tool{name: name, grant_scope: scope, required_action: action},
         %Context{} = context
       ) do
    cond do
      not Grant.has?(context.grant, scope) ->
        {:error, "This token does not grant #{Ixway.MCP.scope_name(scope)}."}

      not is_nil(action) and not Access.allowed?(context.scope, action) ->
        {:error, "Your role does not allow this read."}

      not in_reach?(name, context.grant) ->
        {:error,
         "This token is limited to some projects, and this read covers the whole " <>
           "organization. Use a token with all projects."}

      true ->
        :ok
    end
  end

  defp run("setup_status", args, context), do: Readers.setup_status(args, context)
  defp run("get_settings", args, context), do: Readers.get_settings(args, context)
  defp run("list_providers", args, context), do: Readers.list_providers(args, context)
  defp run("list_models", args, context), do: Readers.list_models(args, context)
  defp run("list_projects", args, context), do: Readers.list_projects(args, context)
  defp run("list_keys", args, context), do: Readers.list_keys(args, context)
  defp run("explain_routing", args, context), do: Readers.explain_routing(args, context)

  defp run("list_routing_profiles", args, context),
    do: ConfigReaders.list_routing_profiles(args, context)

  defp run("list_judges", args, context), do: ConfigReaders.list_judges(args, context)
  defp run("list_subscription_pools", args, context), do: PoolReaders.list(args, context)
  defp run("list_experiments", args, context), do: ConfigReaders.list_experiments(args, context)
  defp run("list_prices", args, context), do: ConfigReaders.list_prices(args, context)
  defp run("recent_changes", args, context), do: Readers.recent_changes(args, context)
  defp run("search_docs", args, context), do: Readers.search_docs(args, context)

  ## Definitions

  defp definition(name, title, description, properties, opts) do
    %Tool{
      name: name,
      title: title,
      description: description,
      input_schema:
        %{"type" => "object", "properties" => properties, "additionalProperties" => false}
        |> then(&if(opts[:required], do: Map.put(&1, "required", opts[:required]), else: &1))
        |> then(&if(opts[:one_of], do: Map.put(&1, "oneOf", opts[:one_of]), else: &1)),
      output_schema: opts[:output],
      grant_scope: :admin_read,
      required_action: opts[:action],
      annotations: @annotations
    }
  end

  defp paging(default) do
    %{
      "offset" => %{"type" => "integer", "minimum" => 0, "description" => "Rows to skip."},
      "limit" => %{
        "type" => "integer",
        "minimum" => 1,
        "maximum" => @page_max,
        "default" => default,
        "description" => "Rows to return."
      }
    }
  end

  defp output(list_key, item) do
    %{
      "type" => "object",
      "properties" => %{
        "source" => %{"type" => "string"},
        list_key => %{"type" => "array", "items" => item},
        "total" => %{"type" => "integer"},
        "next_offset" => %{"type" => ["integer", "null"]},
        "note" => %{"type" => "string"}
      },
      "required" => ["source", list_key]
    }
  end

  defp setup_status do
    definition(
      "setup_status",
      "Setup readiness",
      "What this gateway still needs to route, price and report: the rows of Settings › " <>
        "Setup your role may open (each with state ready, attention or not_set and one " <>
        "sentence of what is true now, and the plan operations that address it, or human_only " <>
        "with a link for Data & Privacy and Sign-in), the path to a first successful request, and " <>
        "the steps only the deployment or a person can take (encryption keys, TLS, OIDC, " <>
        "approvals), each with a docs section id. Reads only.",
      %{},
      output: %{
        "type" => "object",
        "properties" => %{
          "rows" => %{
            "type" => "array",
            "items" => %{
              "type" => "object",
              "properties" => %{
                "id" => %{"type" => "string"},
                "state" => %{"type" => "string", "enum" => ~w(ready attention not_set)},
                "detail" => %{"type" => "string"},
                "human_only" => %{"type" => "boolean"},
                "operations" => %{"type" => "array", "items" => %{"type" => "string"}},
                "doc" => %{"type" => "string"}
              }
            }
          },
          "path_to_first_request" => %{"type" => "array"},
          "path_to_first_priced_request" => %{
            "type" => "array",
            "description" => "Legacy name for path_to_first_request."
          },
          "deployment_steps" => %{"type" => "array"}
        },
        "required" => ["rows", "path_to_first_request", "path_to_first_priced_request"]
      }
    )
  end

  defp get_settings do
    definition(
      "get_settings",
      "Get settings",
      "This installation's current settings, as Settings shows them, for the Settings " <>
        "areas your role opens. Pass keys (1 to #{AskConfiguration.max_keys()} setting keys) " <>
        "or area (one of #{Enum.join(AskConfiguration.areas(), ", ")}); an area read pages by " <>
        "offset. A secret reference says only whether it is set. URLs lose credentials and " <>
        "queries. Settings in areas you cannot open, and Access's sign-in policy, are counted " <>
        "as not_visible and never returned.",
      %{
        "keys" => %{
          "type" => "array",
          "items" => %{"type" => "string", "minLength" => 1, "maxLength" => 120},
          "minItems" => 1,
          "maxItems" => AskConfiguration.max_keys()
        },
        "area" => %{"type" => "string", "enum" => AskConfiguration.areas()},
        "offset" => %{"type" => "integer", "minimum" => 0}
      },
      one_of: [%{"required" => ["keys"]}, %{"required" => ["area"]}],
      output: %{
        "type" => "object",
        "properties" => %{
          "settings" => %{"type" => "array"},
          "not_visible" => %{"type" => "integer"},
          "unknown" => %{"type" => "array", "items" => %{"type" => "string"}},
          "next_offset" => %{"type" => ["integer", "null"]}
        },
        "required" => ["settings", "not_visible"]
      }
    )
  end

  defp list_providers do
    definition(
      "list_providers",
      "List providers",
      "The gateway's backends from the running topology: id, label, provider, dialect, " <>
        "engine, base URL host only (no path or query), lifecycle (ready, draining, disabled), " <>
        "the models it serves (first 20 and a count) and whether a credential is configured " <>
        "(configured, missing, not_needed, client_supplies, codex_account). Never a URL path, " <>
        "credential name or value. " <> Support.untrusted_note(),
      paging(25),
      action: :operator_read,
      output:
        output("providers", %{
          "type" => "object",
          "properties" => %{
            "id" => %{"type" => "string"},
            "host" => %{"type" => ["string", "null"]},
            "lifecycle" => %{"type" => "string"},
            "credential" => %{"type" => "string"}
          }
        })
    )
  end

  defp list_models do
    definition(
      "list_models",
      "List models",
      "Models the running gateway serves, sorted by id, each with the backends that serve it " <>
        "and their lifecycle. Filter by backend id or by a substring of the model id.",
      Map.merge(paging(25), %{
        "backend" => %{"type" => "string", "minLength" => 1, "maxLength" => 200},
        "query" => %{"type" => "string", "minLength" => 1, "maxLength" => 200}
      }),
      action: :operator_read,
      output:
        output("models", %{
          "type" => "object",
          "properties" => %{"model" => %{"type" => "string"}, "backends" => %{"type" => "array"}}
        })
    )
  end

  defp list_projects do
    definition(
      "list_projects",
      "List projects",
      "The projects you administer that this token reaches, as Access › Projects lists them: " <>
        "name, slug, status, observe-only, the model envelope (allowed models, pick or build, " <>
        "content tier, rate ceiling), key defaults, the default routing profile and whether it " <>
        "exists, and built profile names. " <> Support.untrusted_note(),
      paging(25),
      output: output("projects", %{"type" => "object"})
    )
  end

  defp list_keys do
    definition(
      "list_keys",
      "List inference keys",
      "Inference key metadata, as Access › Credentials lists it to you, within this token's " <>
        "projects: name, project, owner kind, status, budget and window, rate limits, expiry, " <>
        "default profile, capture and the latest session activity. A key's token is never " <>
        "returned. status is active (default), revoked or all. " <> Support.untrusted_note(),
      Map.merge(paging(25), %{
        "project_id" => %{"type" => "string", "format" => "uuid"},
        "status" => %{"type" => "string", "enum" => ~w(active revoked all)}
      }),
      output: output("keys", %{"type" => "object"})
    )
  end

  defp explain_routing do
    definition(
      "explain_routing",
      "Explain routing",
      "Why keys route where they do, by the rule the gateway's lookup and Routing › Routing " <>
        "policy use: each level (organization, project, teams, person, key) with its default, " <>
        "the profile a plain model name goes to, and the steps as sentences. Pass exactly one " <>
        "of key_name, project_id (its active keys), person (the owner's email; their active " <>
        "keys) or model (a model name: the backends serving it and the profiles, aliases and " <>
        "defaults routing to it). Explains at most 10 keys you may administer. Needs the " <>
        "Routing area. " <> Support.untrusted_note(),
      %{
        "key_name" => %{"type" => "string", "minLength" => 1, "maxLength" => 200},
        "project_id" => %{"type" => "string", "format" => "uuid"},
        "person" => %{"type" => "string", "minLength" => 3, "maxLength" => 320},
        "model" => %{"type" => "string", "minLength" => 1, "maxLength" => 200}
      },
      one_of: [
        %{"required" => ["key_name"]},
        %{"required" => ["project_id"]},
        %{"required" => ["person"]},
        %{"required" => ["model"]}
      ],
      output: %{
        "type" => "object",
        "properties" => %{
          "explanations" => %{"type" => "array"},
          "model" => %{"type" => "object"},
          "matched" => %{"type" => "integer"},
          "truncated" => %{"type" => "boolean"}
        },
        "required" => ["explanations"]
      }
    )
  end

  defp list_routing_profiles do
    definition(
      "list_routing_profiles",
      "List routing profiles",
      "The organization's routing profiles in full, as Routing › Profiles edits them: " <>
        "models in order (backend/model), strategy and its options, mode, minimum quality, " <>
        "pin, subscription_pool type/scope/owner, location, latency, cost cap, fallbacks, and the strategy's readiness with " <>
        "its reasons. In the fields routing.profile.put takes. Pass name for one profile. " <>
        "Needs the Routing area.",
      Map.merge(paging(10), %{
        "name" => %{"type" => "string", "minLength" => 1, "maxLength" => 128}
      }),
      output: output("profiles", %{"type" => "object"})
    )
  end

  defp list_subscription_pools do
    definition(
      "list_subscription_pools",
      "Subscription pools and configuration choices",
      "Read named subscription pools (view pools), configured subscription connections with quota policy, owner reserves and measured allowance (connections), or active scope owner IDs (people, teams). All views page by offset/limit. Requires Gateway › Providers & Models. No credentials, endpoint paths or provider calls. Use list_routing_profiles(name) for exact model memberships; list_operations describes the reviewed writes. " <>
        Support.untrusted_note(),
      Map.put(paging(10), "view", %{
        "type" => "string",
        "enum" => ~w(pools connections people teams),
        "default" => "pools"
      }),
      output: output("items", %{"type" => "object"})
    )
  end

  defp list_judges do
    definition(
      "list_judges",
      "List judges",
      "The judges (System One and other decision models) of Routing › Judges: name, " <>
        "enabled, provider, model, endpoint host, location, credential source and whether " <>
        "it resolves (never its name or value), thresholds, limits, budget, declared rates, " <>
        "capability cards, and the routing profiles that use each with their models that " <>
        "lack a card. Pass name for one judge's full card descriptions. The name is what a " <>
        "system_one profile's profile option and judge.put take. Needs the Routing area.",
      Map.merge(paging(10), %{
        "name" => %{"type" => "string", "minLength" => 1, "maxLength" => 64}
      }),
      output: output("judges", %{"type" => "object"})
    )
  end

  defp list_experiments do
    definition(
      "list_experiments",
      "List experiments",
      "System One experiments (Routing › Experiments), newest first: the profile each " <>
        "compares, its phase, when that began, why it stopped, and its thresholds. Reads " <>
        "only. Needs the Routing area.",
      paging(10),
      output: output("experiments", %{"type" => "object"})
    )
  end

  defp list_prices do
    definition(
      "list_prices",
      "List prices",
      "The rate each route (backend/model) is priced at now, per meter, as Model Pricing › Prices " <>
        "shows: USD per million tokens, provenance and scope, and unpriced when input or " <>
        "output has no rate. Filter by backend, a model substring, or unpriced_only. Needs " <>
        "the Model Pricing area.",
      Map.merge(paging(25), %{
        "backend" => %{"type" => "string", "minLength" => 1, "maxLength" => 200},
        "query" => %{"type" => "string", "minLength" => 1, "maxLength" => 200},
        "unpriced_only" => %{"type" => "boolean"}
      }),
      output: output("routes", %{"type" => "object"})
    )
  end

  defp recent_changes do
    definition(
      "recent_changes",
      "Recent changes",
      "The configuration change log, newest first: setting changes in the Settings areas " <>
        "your role opens (key, area, updated or reset, person or automation, source, time) " <>
        "and, if you manage the secrets vault, credential changes (purpose and action only). " <>
        "Also project, envelope, profile, key and price changes you may administer (changed " <>
        "field names only). Each names its source; an applied MCP plan's change reads source " <>
        "mcp with its plan_id. Never a value. kind is all (default), settings, credentials or " <>
        "configuration. Page with before, the next_before a result returned.",
      %{
        "limit" => %{"type" => "integer", "minimum" => 1, "maximum" => @page_max, "default" => 20},
        "before" => %{"type" => "string", "maxLength" => 80},
        "kind" => %{"type" => "string", "enum" => ~w(all settings credentials configuration)}
      },
      output: %{
        "type" => "object",
        "properties" => %{
          "changes" => %{"type" => "array"},
          "next_before" => %{"type" => ["string", "null"]}
        },
        "required" => ["changes"]
      }
    )
  end

  defp search_docs do
    definition(
      "search_docs",
      "Search the configuration guide",
      "This installation's configuration guide. Pass query (words) for matching sections " <>
        "with ids, titles and short excerpts; setting_key for the section that explains a " <>
        "setting; or section (an id such as routing-policy#descent) for that section's text.",
      %{
        "query" => %{"type" => "string", "minLength" => 1, "maxLength" => @docs_query_chars},
        "setting_key" => %{"type" => "string", "minLength" => 1, "maxLength" => 120},
        "section" => %{"type" => "string", "minLength" => 3, "maxLength" => 200},
        "limit" => %{"type" => "integer", "minimum" => 1, "maximum" => 10, "default" => 8}
      },
      action: :self_read,
      one_of: [
        %{"required" => ["query"]},
        %{"required" => ["setting_key"]},
        %{"required" => ["section"]}
      ],
      output: %{
        "type" => "object",
        "properties" => %{
          "hits" => %{"type" => "array"},
          "markdown" => %{"type" => "string"}
        }
      }
    )
  end

  ## Validation

  defp validate("setup_status", args), do: known(args, [])

  defp validate("get_settings", args) do
    with {:ok, args} <- known(args, ~w(keys area offset)), do: settings_args(args)
  end

  defp validate(name, args) when name in ~w(list_providers list_projects),
    do: with({:ok, args} <- known(args, ~w(offset limit)), do: paged(args, 25))

  defp validate("list_models", args) do
    with {:ok, args} <- known(args, ~w(offset limit backend query)),
         {:ok, args} <- paged(args, 25),
         {:ok, args} <- optional_string(args, "backend", 200),
         do: optional_string(args, "query", 200)
  end

  defp validate("list_keys", args) do
    with {:ok, args} <- known(args, ~w(offset limit project_id status)),
         {:ok, args} <- paged(args, 25),
         {:ok, args} <- optional_uuid(args, "project_id") do
      case Map.get(args, "status", "active") do
        status when status in ~w(active revoked all) -> {:ok, Map.put(args, "status", status)}
        _other -> {:error, "status is one of active, revoked or all."}
      end
    end
  end

  defp validate("explain_routing", args) do
    with {:ok, args} <- known(args, ~w(key_name project_id person model)) do
      case Map.keys(args) do
        ["key_name"] ->
          required_string(args, "key_name", 200)

        ["project_id"] ->
          optional_uuid(args, "project_id")

        ["person"] ->
          required_string(args, "person", 320)

        ["model"] ->
          required_string(args, "model", 200)

        _other ->
          {:error, "explain_routing takes exactly one of key_name, project_id, person or model."}
      end
    end
  end

  defp validate(name, args) when name in ~w(list_routing_profiles list_judges) do
    max = if name == "list_judges", do: 64, else: 128

    with {:ok, args} <- known(args, ~w(offset limit name)),
         {:ok, args} <- paged(args, 10),
         do: optional_string(args, "name", max)
  end

  defp validate("list_experiments", args),
    do: with({:ok, args} <- known(args, ~w(offset limit)), do: paged(args, 10))

  defp validate("list_subscription_pools", args) do
    with {:ok, args} <- known(args, ~w(offset limit view)),
         {:ok, args} <- paged(args, 10) do
      case Map.get(args, "view", "pools") do
        view when view in ~w(pools connections people teams) -> {:ok, Map.put(args, "view", view)}
        _ -> {:error, "view is pools, connections, people or teams."}
      end
    end
  end

  defp validate("list_prices", args) do
    with {:ok, args} <- known(args, ~w(offset limit backend query unpriced_only)),
         {:ok, args} <- paged(args, 25),
         {:ok, args} <- optional_string(args, "backend", 200),
         {:ok, args} <- optional_string(args, "query", 200) do
      case Map.get(args, "unpriced_only", false) do
        flag when is_boolean(flag) -> {:ok, args}
        _other -> {:error, "unpriced_only is true or false."}
      end
    end
  end

  defp validate("recent_changes", args) do
    with {:ok, args} <- known(args, ~w(limit before kind)),
         {:ok, limit} <- integer(args, "limit", 20, 1, @page_max),
         {:ok, before} <- cursor(args["before"]) do
      case Map.get(args, "kind", "all") do
        kind when kind in ~w(all settings credentials configuration) ->
          {:ok, %{"limit" => limit, "before" => before, "kind" => kind}}

        _other ->
          {:error, "kind is one of all, settings, credentials or configuration."}
      end
    end
  end

  defp validate("search_docs", args) do
    with {:ok, args} <- known(args, ~w(query setting_key section limit)),
         {:ok, limit} <- integer(args, "limit", 8, 1, 10),
         do: docs_args(Map.drop(args, ["limit"]), limit)
  end

  defp settings_args(%{"keys" => _, "area" => _}),
    do: {:error, "get_settings takes exactly one of keys or area."}

  defp settings_args(%{"keys" => _, "offset" => _}),
    do: {:error, "offset pages an area read; a keys read returns every key named."}

  defp settings_args(%{"keys" => _} = args), do: ask_settings_args(Map.take(args, ["keys"]))

  defp settings_args(%{"area" => area} = args) do
    with {:ok, normalized} <- ask_settings_args(%{"area" => area}),
         {:ok, offset} <- integer(args, "offset", 0, 0, 10_000),
         do: {:ok, Map.put(normalized, "offset", offset)}
  end

  defp settings_args(_neither), do: {:error, "get_settings takes exactly one of keys or area."}

  # Ask's own validation, so a key list or an area means what it means to Ask.
  defp ask_settings_args(args) do
    case AskTools.validate("get_settings", args) do
      {:ok, :get_settings, normalized} -> {:ok, normalized}
      {:error, message} -> {:error, message}
    end
  end

  defp docs_args(%{"query" => query} = only, limit)
       when map_size(only) == 1 and is_binary(query) do
    query = String.trim(query)

    if query != "" and String.length(query) <= @docs_query_chars,
      do: {:ok, %{"query" => query, "limit" => limit}},
      else: {:error, "query is 1 to #{@docs_query_chars} characters."}
  end

  defp docs_args(%{"setting_key" => _} = only, _limit) when map_size(only) == 1,
    do: required_string(only, "setting_key", 120)

  defp docs_args(%{"section" => "docs:" <> id} = only, _limit) when map_size(only) == 1,
    do: section(id)

  defp docs_args(%{"section" => id} = only, _limit) when map_size(only) == 1 and is_binary(id),
    do: section(id)

  defp docs_args(_other, _limit),
    do: {:error, "search_docs takes exactly one of query, setting_key or section."}

  defp section(id) do
    if Regex.match?(~r/\A[a-z0-9-]+#[a-z0-9-]+\z/, id),
      do: {:ok, %{"section" => id}},
      else: {:error, "section is an id like intelligence#ask, as a query returns it."}
  end

  defp known(args, allowed) do
    case Enum.reject(Map.keys(args), &(&1 in allowed)) do
      [] ->
        {:ok, args}

      extra ->
        takes = if allowed == [], do: "no arguments", else: Enum.join(allowed, ", ")
        {:error, "This tool takes #{takes}; not #{Enum.map_join(extra, ", ", &to_string/1)}."}
    end
  end

  defp paged(args, default) do
    with {:ok, offset} <- integer(args, "offset", 0, 0, 1_000_000),
         {:ok, limit} <- integer(args, "limit", default, 1, @page_max),
         do: {:ok, Map.merge(args, %{"offset" => offset, "limit" => limit})}
  end

  defp integer(args, key, default, min, max) do
    case Map.get(args, key, default) do
      value when is_integer(value) and value >= min and value <= max -> {:ok, value}
      _other -> {:error, "#{key} is an integer from #{min} to #{max}."}
    end
  end

  defp required_string(args, key, max) do
    case args[key] do
      value when is_binary(value) and byte_size(value) >= 1 and byte_size(value) <= max ->
        {:ok, %{key => value}}

      _other ->
        {:error, "#{key} is a string of 1 to #{max} bytes."}
    end
  end

  defp optional_string(args, key, max) do
    case args[key] do
      nil ->
        {:ok, args}

      value when is_binary(value) and byte_size(value) >= 1 and byte_size(value) <= max ->
        {:ok, args}

      _other ->
        {:error, "#{key} is a string of 1 to #{max} bytes."}
    end
  end

  defp optional_uuid(args, key) do
    case args[key] do
      nil ->
        {:ok, args}

      value when is_binary(value) ->
        if Regex.match?(@uuid, String.downcase(value)),
          do: {:ok, Map.put(args, key, String.downcase(value))},
          else: {:error, "#{key} is a project id (a UUID)."}

      _other ->
        {:error, "#{key} is a project id (a UUID)."}
    end
  end

  defp cursor(nil), do: {:ok, nil}

  defp cursor(value) when is_binary(value) do
    case Readers.parse_cursor(value) do
      {:ok, cursor} -> {:ok, cursor}
      :error -> {:error, "before is the next_before a recent_changes result returned."}
    end
  end

  defp cursor(_other), do: {:error, "before is the next_before a recent_changes result returned."}
end
