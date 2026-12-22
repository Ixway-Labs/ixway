defmodule Ixway.Setup.Readiness do
  @moduledoc """
  What a gateway still needs to route, price and report: the nine rows of
  Settings › Setup (ADR-0248 decision 7), and the path to a first successful
  request.

  Each row is computed from live state: the registry and the settings and
  price caches in ETS, and recorded rows in Postgres. It reads Postgres, so it
  is off the request path; Setup reads it, and Ask may.

  A row carries a state, one sentence of what is true now, the Configure area
  and tab that change it, and the docs section that explains it. The states:

    * `:ready`: nothing here blocks routing, pricing or reporting.
    * `:attention`: something is configured and not working as configured.
    * `:not_set`: nothing is configured, and the gateway runs without it.

  Where a row is changed by a setting, its area and tab are the setting's own
  (`SettingPresentation.area/1`), so a setting that moves tab moves the link
  with it. `where/1` answers without reading anything, so a reader can drop
  the rows it may not open before any are computed.

  `report/1` gathers each fact once. `build/2` is the pure half: each row's
  states can be tested without staging the state behind them, which matters
  for facts no test can stage, such as this node's queue set.

  To add a readiness check, give it an ID in `@rows`, point it at its
  owning Configure tab and guide section, then implement `facts/1` and
  `build/2`. The mail row in `test/ixway/setup/readiness_test.exs` is a
  worked example. Exercise the restricted caller in
  `test/ixway/ask_configuration_test.exs` when the check introduces a new
  permission boundary. Ask exposes the row's fixed title and state.
  """

  import Ecto.Query

  alias Ixway.Accounts.{OIDC, UserToken}
  alias Ixway.Execution.Project
  alias Ixway.Gateway.{Backend, Key, Registry}
  alias Ixway.Gateway.Routing.Declared
  alias Ixway.Intelligence.Readiness, as: IntelligenceReadiness
  alias Ixway.Observe.{Ledger, Overview, RequestRecord, Routing}
  alias Ixway.Operator.{GatewayConfig, MailerConfig, Secrets, SettingPresentation, Settings}
  alias Ixway.Org.{Principal, Unit}
  alias Ixway.Pricing.{Basis, PriceRow, Table, UndeclaredPrice}
  alias Ixway.Repo

  @type id ::
          :providers
          | :client_keys
          | :pricing
          | :routing_profiles
          | :routing_policy
          | :mail
          | :labeling
          | :data
          | :sign_in
  @type state :: :ready | :attention | :not_set
  @type action :: nil | :load_prices | {:open_profile, String.t()}
  @type row :: %{
          id: id(),
          title: String.t(),
          state: state(),
          detail: String.t(),
          area: String.t(),
          tab: String.t() | nil,
          doc: String.t(),
          action: action()
        }
  @type step :: %{
          id: :provider | :client | :first_request,
          label: String.t(),
          note: String.t() | nil,
          state: :done | :next | :todo
        }

  # Board order. A row changed by a setting names the
  # setting; the rest name their editor's page.
  @rows [
    providers: %{
      title: "Providers",
      where: {"providers", nil},
      doc: "providers-and-models#provider-types"
    },
    client_keys: %{
      title: "Client keys",
      where: {"access", "credentials"},
      doc: "access#inference-keys"
    },
    pricing: %{
      title: "Pricing",
      where: {"pricing", nil},
      doc: "pricing#refreshing-provider-pricing"
    },
    routing_profiles: %{
      title: "Routing profiles",
      where: {"routing", "profiles"},
      doc: "routing-profiles#when-a-strategy-declines"
    },
    routing_policy: %{
      title: "Routing policy",
      where: {"routing", "policy"},
      doc: "routing-policy#descent"
    },
    mail: %{title: "Mail", setting: "mailer.adapter", doc: "instance#mail"},
    labeling: %{
      title: "Ixway Intelligence",
      where: {"intelligence", nil},
      doc: "intelligence#readiness"
    },
    data: %{
      title: "Data & privacy",
      setting: "gateway.raw_capture",
      doc: "data-and-privacy#retention"
    },
    sign_in: %{
      title: "Sign-in",
      setting: "security.require_mfa_for_authority_roles",
      doc: "access#reauthentication"
    }
  ]

  @ids Keyword.keys(@rows)

  # The settings each row reads, for an environment value its setting cannot
  # read: the resolution falls back without raising, so this is where it shows.
  @row_settings %{
    mail: ~w(mailer.adapter mailer.from mailer.domain),
    labeling: ~w(extract.backend extract.model extract.base_url),
    data: ~w(gateway.raw_capture retention.raw_capture_days retention.forget_content_days)
  }

  # The rows the path to a first successful request reads, whoever is looking.
  @path_facts [:providers, :client_keys, :first_request]

  @decision_window_days 7
  @state_order %{attention: 0, not_set: 1, ready: 2}

  @mail_providers %{
    "resend" => "Resend",
    "brevo" => "Brevo",
    "postmark" => "Postmark",
    "sendgrid" => "SendGrid",
    "mailgun" => "Mailgun"
  }

  @doc "The nine rows, in board order."
  @spec ids() :: [id()]
  def ids, do: @ids

  @doc "The Configure area and tab (`nil` for an area's first) that change a row."
  @spec where(id :: id()) :: {String.t(), String.t() | nil}
  def where(id) do
    case Keyword.fetch!(@rows, id) do
      %{where: where} -> where
      %{setting: key} -> key |> SettingPresentation.area() |> then(&{&1.area, &1.tab})
    end
  end

  @doc """
  The rows `ids` names, needing attention first, then not set, then ready,
  and the path to a first successful request. The path reads providers, keys and
  successful client traffic whoever is looking: it says whether a step is done, never what was
  configured.
  """
  @spec report(ids :: [id()]) :: %{rows: [row()], path: [step()]}
  def report(ids \\ @ids) do
    rows_facts = Map.new(ids, &{&1, facts(&1)})

    facts =
      Enum.reduce(@path_facts -- ids, rows_facts, fn id, acc ->
        Map.put(acc, id, checklist_facts(id))
      end)

    rows =
      ids
      |> Enum.map(&build(&1, facts[&1]))
      |> Enum.with_index()
      |> Enum.sort_by(fn {row, index} -> {@state_order[row.state], index} end)
      |> Enum.map(&elem(&1, 0))

    %{rows: rows, path: path(facts)}
  end

  @doc "Organization-wide readiness for the Setup marker. Only the aggregate leaves this check."
  @spec complete?() :: boolean()
  def complete? do
    Enum.all?(@ids, fn
      :labeling -> row(:labeling).state != :attention
      required -> row(required).state == :ready
    end)
  end

  @doc "One row, read now."
  @spec row(id :: id()) :: row()
  def row(id), do: build(id, facts(id))

  @doc "The live facts one row is computed from."
  @spec facts(id :: id() | :first_request) :: map()
  def facts(:providers) do
    backends = live_backends()

    %{
      backends: Enum.map(backends, &Backend.id/1),
      models: backends |> Enum.flat_map(&Backend.served_models/1) |> Enum.uniq() |> length(),
      # A missing catalogue default is left out: it names no safe default for
      # a client that names no model, which every new installation lacks and
      # which routes nothing wrongly.
      warnings:
        for %{code: code} = warning <- GatewayConfig.catalogue_status().warnings,
            code != "missing_catalog_default" do
          %{code: code, backends: Enum.map(Map.get(warning, :affected_backends, []), & &1.id)}
        end
    }
  end

  def facts(:client_keys) do
    # ADR-0271: projects whose keys' requests pass through unchanged.
    observe_only =
      Repo.aggregate(
        from(p in Project, where: p.status == "active" and p.observe_only),
        :count
      )

    Map.put(client_activity(), :observe_only, observe_only)
  end

  def facts(:pricing) do
    now = DateTime.utc_now()
    {by_design, others} = Enum.split_with(live_backends(), &unpriced_by_design?/1)
    {local, priceable} = Enum.split_with(others, &Basis.local_tokens?/1)

    models =
      for backend <- priceable,
          is_nil(backend.cost_model),
          model <- Backend.served_models(backend),
          do: {backend.id, model}

    %{
      price_rows: Repo.aggregate(PriceRow, :count),
      models: length(models),
      unpriced: for({backend, model} <- models, not priced?(model, backend, now), do: model),
      local: for(backend <- local, Backend.served_models(backend) != [], do: Backend.id(backend)),
      local_policy: UndeclaredPrice.policy(:local),
      local_unpriced:
        for(
          backend <- local,
          model <- Backend.served_models(backend),
          not local_priced?(model, backend.id, now),
          uniq: true,
          do: model
        ),
      by_design: Enum.map(by_design, &Backend.id/1)
    }
  end

  def facts(:routing_profiles) do
    profiles =
      Registry.intents()
      |> Enum.map(fn intent ->
        %{name: intent.name, mode: intent.mode, module: strategy_module(intent.strategy)}
      end)
      |> Enum.sort_by(& &1.name)

    enforced =
      for %{mode: :enforce, module: module, name: name} <- profiles,
          module != Declared,
          do: name

    since = DateTime.add(DateTime.utc_now(), -@decision_window_days, :day)

    %{
      profiles: profiles,
      outcomes: Routing.enforced_outcomes(since, enforced),
      window_days: @decision_window_days
    }
  end

  def facts(:routing_policy) do
    keys =
      Repo.all(
        from k in Key,
          where: k.status == "active" and not is_nil(k.default_intent) and k.default_intent != "",
          select: %{level: :key, subject: k.name, intent: k.default_intent}
      )

    principals =
      Repo.all(
        from p in Principal,
          where: p.status == "active" and not is_nil(p.default_intent) and p.default_intent != "",
          select: %{level: :person, subject: p.display_name, intent: p.default_intent}
      )

    project_id = Project.default_id()

    units =
      Repo.all(
        from u in Unit,
          where: u.status == "active" and not is_nil(u.default_intent) and u.default_intent != "",
          order_by: u.path,
          select: %{
            level: :team,
            subject: u.path,
            intent: u.default_intent,
            root?: is_nil(u.parent_id) and u.project_id == ^project_id,
            locked?: u.default_intent_override
          }
      )

    defaults = keys ++ principals ++ units

    %{
      organization: Enum.find(units, & &1.root?),
      defaults: Enum.frequencies_by(defaults, & &1.level),
      dangling: Enum.filter(defaults, &(Registry.intent(&1.intent) == :error))
    }
  end

  def facts(:mail) do
    %{
      adapter: Settings.value!("mailer.adapter"),
      from: Settings.value!("mailer.from") || MailerConfig.current_from(),
      domain: Settings.value!("mailer.domain"),
      credential?: mail_credential?(),
      invalid: invalid(:mail)
    }
  end

  def facts(:labeling) do
    %{state: IntelligenceReadiness.summary(), invalid: invalid(:labeling)}
  end

  def facts(:data) do
    %{
      capture?: Settings.value!("gateway.raw_capture"),
      raw_days: Settings.value!("retention.raw_capture_days"),
      forget_days: Settings.value!("retention.forget_content_days"),
      invalid: invalid(:data)
    }
  end

  def facts(:sign_in),
    do: %{
      oidc?: OIDC.enabled?(),
      idle_minutes: Settings.value!("security.browser_session_idle_minutes")
    }

  def facts(:first_request), do: %{successful?: Ledger.successful_client_request?()}

  @doc "The bell and notification checklist read first-request progress from the reconciled overview."
  @spec notification_path() :: [step()]
  def notification_path do
    path(%{
      providers: checklist_facts(:providers),
      client_keys: checklist_facts(:client_keys),
      first_request: %{successful?: Overview.successful_client_request?()}
    })
  end

  @doc "A row from its facts: the pure half of `row/1`."
  @spec build(id :: id(), facts :: map()) :: row()
  def build(id, %{invalid: [%{env: env} | _]}),
    do:
      row(
        id,
        :attention,
        "#{env} holds a value ixway cannot read, so the saved or default value applies."
      )

  def build(:providers, %{backends: [], warnings: []}),
    do:
      row(:providers, :not_set, "No provider yet, so the gateway has nowhere to send a request.")

  def build(:providers, %{warnings: [warning | rest]}),
    do: row(:providers, :attention, warning_text(warning) <> more(length(rest), "problem"))

  def build(:providers, %{backends: backends, models: models}) do
    row(
      :providers,
      :ready,
      "#{names(backends)} — #{plural(length(backends), "provider")}, " <>
        "#{plural(models, "model")} enabled."
    )
  end

  def build(:client_keys, %{keys: 0}),
    do: row(:client_keys, :not_set, "No client key issued, so no client can send a request.")

  def build(:client_keys, %{keys: keys, last_request_at: last, now: now} = facts) do
    arrived =
      if last,
        do: "the last request arrived #{ago(last, now)}",
        else: "no request has arrived yet"

    row(
      :client_keys,
      :ready,
      "#{plural(keys, "key")} issued; #{arrived}." <> observe_only(facts[:observe_only])
    )
  end

  # What a local model without a declared rate costs is the local pricing
  # policy's answer (ADR-0300); the row names it, and Model Pricing, where
  # the row links, holds the setting.
  def build(:pricing, %{models: 0, local: [_ | _] = local} = facts),
    do:
      row(
        :pricing,
        if(Map.get(facts, :local_unpriced, []) == [], do: :ready, else: :attention),
        "#{names(local)} uses local token pricing." <>
          local_note(facts) <> by_design(facts.by_design)
      )

  def build(:pricing, %{models: 0, by_design: []}),
    do: row(:pricing, :not_set, "No provider serves a model to price yet.")

  def build(:pricing, %{models: 0} = facts),
    do: row(:pricing, :ready, String.trim_leading(by_design(facts.by_design)))

  def build(:pricing, %{price_rows: 0} = facts),
    do:
      row(
        :pricing,
        :not_set,
        "No prices loaded, so spend shows as —." <> by_design(facts.by_design),
        :load_prices
      )

  def build(:pricing, %{unpriced: [_ | _] = unpriced} = facts) do
    row(
      :pricing,
      :attention,
      "#{plural(length(unpriced), "model")} unpriced, so their spend shows as —: " <>
        sample(unpriced) <> "." <> by_design(facts.by_design),
      :load_prices
    )
  end

  def build(:pricing, facts),
    do:
      row(
        :pricing,
        :ready,
        "Every model is priced (#{plural(facts.models, "model")})." <>
          local_note(facts) <> by_design(facts.by_design)
      )

  def build(:routing_profiles, %{profiles: []}),
    do:
      row(
        :routing_profiles,
        :not_set,
        "No routing profiles, so a client reaches a model only by naming it."
      )

  def build(:routing_profiles, %{profiles: profiles} = facts) do
    enforced = for %{mode: :enforce, name: name} <- profiles, do: name

    case Enum.filter(facts.outcomes, &(&1.intent in enforced and Routing.declines_most?(&1))) do
      [] ->
        modes = Enum.frequencies_by(profiles, & &1.mode)

        row(
          :routing_profiles,
          :ready,
          "#{plural(length(profiles), "profile")}: " <>
            "#{Map.get(modes, :enforce, 0)} Enforced, #{Map.get(modes, :shadow, 0)} Shadow."
        )

      [worst | rest] ->
        row(
          :routing_profiles,
          :attention,
          "#{worst.intent} is Enforced but decided #{count(worst.decided)} of " <>
            "#{count(worst.requests)} requests in the last #{facts.window_days} days" <>
            fallback_text(worst.fallback) <>
            ", so the rest used declared order." <> more(length(rest), "profile"),
          {:open_profile, worst.intent}
        )
    end
  end

  def build(:routing_policy, %{dangling: [first | rest]}) do
    row(
      :routing_policy,
      :attention,
      "The #{first.level} default #{first.subject} → #{first.intent} names no routing profile, " <>
        "so its requests go to the model the client asked for." <>
        more(length(rest), "default")
    )
  end

  def build(:routing_policy, %{organization: nil, defaults: defaults})
      when map_size(defaults) == 0,
      do:
        row(
          :routing_policy,
          :not_set,
          "No organization default. A plain model name goes to the model the client asked for."
        )

  def build(:routing_policy, %{organization: organization, defaults: defaults}) do
    own = own_defaults(defaults, organization)

    lead =
      case organization do
        nil -> "No organization default"
        %{intent: intent, locked?: true} -> "Organization default: #{intent}, locked"
        %{intent: intent} -> "Organization default: #{intent}"
      end

    row(:routing_policy, :ready, lead <> if(own == "", do: ".", else: "; #{own}."))
  end

  def build(:mail, %{adapter: adapter}) when adapter in ~w(log local test) do
    where =
      case adapter do
        "log" -> "go to the private operator mailbox"
        "local" -> "go to the development mailbox"
        "test" -> "are captured by the test adapter and never sent"
      end

    row(:mail, :not_set, "Invitations and sign-in links #{where}.")
  end

  def build(:mail, %{adapter: adapter, credential?: false}),
    do:
      row(
        :mail,
        :attention,
        "#{provider(adapter)} is chosen but has no API key, so no mail is delivered."
      )

  def build(:mail, %{adapter: "mailgun", domain: domain}) when domain in [nil, ""],
    do: row(:mail, :attention, "Mailgun is chosen but has no domain, so no mail is delivered.")

  def build(:mail, %{adapter: adapter, from: from}),
    do: row(:mail, :ready, "#{provider(adapter)} is configured to send from #{from}.")

  def build(:labeling, %{state: :off}),
    do:
      row(:labeling, :not_set, "Optional. Connect a model for labels, Ask or routing assistance.")

  def build(:labeling, %{state: :needs_setup}),
    do:
      row(
        :labeling,
        :attention,
        "A selected Intelligence feature needs setup. Review its prerequisites."
      )

  def build(:labeling, %{state: :ready}),
    do:
      row(
        :labeling,
        :ready,
        "The selected Intelligence features have their configuration in place."
      )

  def build(:data, %{capture?: true, raw_days: nil}),
    do:
      row(
        :data,
        :attention,
        "Raw capture on and kept indefinitely: stored request and response bodies are never deleted."
      )

  def build(:data, facts) do
    capture =
      if facts.capture?,
        do: "Raw capture on, kept #{plural(facts.raw_days, "day")}",
        else: "Raw capture off"

    content =
      if facts.forget_days,
        do: "stored content forgotten after #{plural(facts.forget_days, "day")}",
        else: "stored content kept until deleted"

    row(:data, :ready, "#{capture}; #{content}.")
  end

  def build(:sign_in, facts) do
    idle = SettingPresentation.browser_inactivity_label(facts.idle_minutes)

    maximum =
      UserToken.browser_hard_lifetime_seconds()
      |> div(60)
      |> SettingPresentation.browser_inactivity_label()

    window = "Browser sessions expire after #{idle} of inactivity or #{maximum} from sign-in."

    sso =
      if facts.oidc?,
        do:
          " A single sign-on client is configured. Check discovery and callbacks with Ixway.Release.standalone_signin_check().",
        else: " Single sign-on is not configured."

    row(:sign_in, :ready, window <> sso)
  end

  # The sidebar and Notifications only need the three checklist facts. Reading
  # the provider row's catalogue warnings would also project every routing profile.
  defp checklist_facts(:providers), do: %{backends: Enum.map(live_backends(), &Backend.id/1)}
  defp checklist_facts(:client_keys), do: %{keys: active_client_keys(DateTime.utc_now())}
  defp checklist_facts(id), do: facts(id)

  defp active_client_keys(now) do
    Repo.aggregate(
      from(k in Key,
        where:
          k.status == "active" and is_nil(k.role) and
            (is_nil(k.expires_at) or k.expires_at > ^now)
      ),
      :count
    )
  end

  defp client_activity do
    now = DateTime.utc_now()

    # Newest first along the `requested_at` index, stopping at the first
    # request a client key made: ixway's own (Ask, labeling) do not count.
    last =
      Repo.one(
        from r in RequestRecord,
          join: k in Key,
          on: k.id == r.virtual_key_id,
          where: is_nil(k.role),
          order_by: [desc: r.requested_at],
          limit: 1,
          select: r.requested_at
      )

    %{keys: active_client_keys(now), last_request_at: last, now: now}
  end

  @doc "The path to a first successful request, from the facts `report/1` gathered."
  @spec path(facts :: map()) :: [step()]
  def path(facts) do
    providers = facts.providers
    keys = facts.client_keys

    [
      {:provider, "Connect a provider", providers.backends != [], nil},
      {:client, "Get a client key", keys.keys > 0, nil},
      {:first_request, "Send your first request", facts.first_request.successful?, nil}
    ]
    |> Enum.map_reduce(false, fn {id, label, done?, note}, next_taken? ->
      cond do
        done? -> {%{id: id, label: label, note: nil, state: :done}, next_taken?}
        next_taken? -> {%{id: id, label: label, note: note, state: :todo}, true}
        true -> {%{id: id, label: label, note: note, state: :next}, true}
      end
    end)
    |> elem(0)
  end

  ## Rows

  defp row(id, state, detail, action \\ nil) do
    meta = Keyword.fetch!(@rows, id)
    {area, tab} = where(id)

    %{
      id: id,
      title: meta.title,
      state: state,
      detail: detail,
      area: area,
      tab: tab,
      doc: meta.doc,
      action: action
    }
  end

  defp fallback_text(nil), do: ""
  defp fallback_text(reason), do: " (most often: #{String.replace(reason, "_", " ")})"

  defp warning_text(%{code: "backend_not_loaded", backends: ids}),
    do: "#{names(ids)} could not be built from the saved topology, so nothing routes to them."

  defp warning_text(%{code: "empty_model_catalogue"}),
    do: "No provider publishes a model a client can name."

  defp warning_text(%{code: "backend_serves_no_models", backends: ids}),
    do: "#{names(ids)} serves no models: declare its model ids."

  defp warning_text(%{code: code}), do: "The model catalogue reports #{code}."

  defp own_defaults(defaults, organization) do
    teams = Map.get(defaults, :team, 0) - if(organization, do: 1, else: 0)

    [
      {Map.get(defaults, :key, 0), "key"},
      {Map.get(defaults, :person, 0), "person"},
      {teams, "team"}
    ]
    |> Enum.filter(fn {n, _noun} -> n > 0 end)
    |> case do
      [] -> ""
      parts -> Enum.map_join(parts, ", ", fn {n, noun} -> plural(n, noun) end) <> " set their own"
    end
  end

  defp local_note(%{local: [_ | _], local_policy: policy} = facts) do
    policy_text =
      " Local tokens without a declared rate: #{UndeclaredPrice.describe(:local, policy)}"

    case Map.get(facts, :local_unpriced, []) do
      [] ->
        policy_text <> "."

      models ->
        policy_text <>
          ", so requests to #{plural(length(models), "local model")} settle unpriced: " <>
          "#{sample(models)}." <>
          " Declare a rate, $0 included, or change the policy in Model Pricing."
    end
  end

  defp local_note(_facts), do: ""

  defp by_design([]), do: ""

  defp by_design(ids),
    do: " #{names(ids)} #{if(length(ids) == 1, do: "stays", else: "stay")} unpriced on purpose."

  defp provider(adapter), do: Map.get(@mail_providers, adapter, adapter)

  ## Facts

  defp live_backends do
    Registry.backends()
    |> Enum.map(&Backend.normalize/1)
    |> Enum.reject(&(&1.lifecycle == :disabled))
  end

  # Subscription-backed requests carry no per-request token cost.
  defp unpriced_by_design?(backend),
    do:
      is_nil(backend.cost_model) and
        (not is_nil(backend.codex_account_id) or
           not is_nil(backend.subscription))

  defp priced?(model, backend_id, at),
    do: Enum.all?(~w(input output), &(Table.resolve(model, &1, at, backend_id) != :unpriced))

  defp local_priced?(model, backend_id, at),
    do:
      Enum.all?(
        ~w(input output),
        &(UndeclaredPrice.local_rate(model, &1, at, backend_id) != :unpriced)
      )

  defp strategy_module({module, _opts}), do: module
  defp strategy_module(_default), do: Declared

  # `MailerConfig.apply/0`'s order: the environment's key wins, else the
  # vault reference.
  defp mail_credential? do
    case System.get_env("MAILER_API_KEY") do
      value when is_binary(value) and value != "" ->
        true

      _unset ->
        case Settings.value!("mailer.api_key_secret") do
          name when is_binary(name) and name != "" -> match?({:ok, _}, Secrets.fetch(name))
          _unset -> false
        end
    end
  end

  defp invalid(id) do
    for key <- Map.fetch!(@row_settings, id),
        {:ok, %{invalid: invalid}} <- [Settings.resolve(key)],
        do: invalid
  end

  ## Words

  defp names(ids) do
    case Enum.split(ids, 3) do
      {shown, []} -> Enum.join(shown, " · ")
      {shown, rest} -> Enum.join(shown, " · ") <> " and #{length(rest)} more"
    end
  end

  defp sample(models) do
    case Enum.split(models, 3) do
      {shown, []} -> Enum.join(shown, ", ")
      {shown, rest} -> Enum.join(shown, ", ") <> " and #{length(rest)} more"
    end
  end

  defp more(0, _noun), do: ""
  defp more(1, noun), do: " 1 more #{noun} needs attention."
  defp more(n, noun), do: " #{count(n)} more #{noun}s need attention."

  defp observe_only(1),
    do: " 1 project is observe-only: its requests pass through unchanged."

  defp observe_only(count) when is_integer(count) and count > 1,
    do: " #{plural(count, "project")} are observe-only: their requests pass through unchanged."

  defp observe_only(_none), do: ""

  defp plural(1, noun), do: "1 #{noun}"
  defp plural(n, "person"), do: "#{count(n)} people"
  defp plural(n, noun), do: "#{count(n)} #{noun}s"

  defp count(n) when n >= 1000,
    do:
      n
      |> Integer.to_string()
      |> String.reverse()
      |> String.replace(~r/(\d{3})(?=\d)/, "\\1,")
      |> String.reverse()

  defp count(n), do: Integer.to_string(n)

  defp ago(at, now) do
    seconds = max(DateTime.diff(now, at), 0)

    cond do
      seconds < 60 -> "just now"
      seconds < 3_600 -> plural(div(seconds, 60), "minute") <> " ago"
      seconds < 86_400 -> plural(div(seconds, 3_600), "hour") <> " ago"
      true -> plural(div(seconds, 86_400), "day") <> " ago"
    end
  end
end
