defmodule IxwayWeb.Configure.ProvidersComponents.Wizard do
  @moduledoc "Provider setup steps, credential choices, model selection and rate preview."

  use IxwayWeb, :html

  alias IxwayWeb.Configure.{ProvidersModels, ProvidersWizard}
  alias IxwayWeb.Metric

  @doc "Renders the provider wizard with the owning component’s save slot."
  @spec wizard(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def wizard(assigns) do
    kind = ProvidersWizard.kind(assigns.wizard.kind)

    assigns =
      assign(assigns,
        kind: kind,
        will_write:
          kind &&
            ProvidersWizard.will_write(
              assigns.wizard.params,
              assigns.wizard.models,
              assigns.wizard.prices,
              kind
            ),
        form:
          to_form(used(assigns.wizard.params, assigns.wizard.error),
            as: :provider,
            errors: wizard_errors(assigns.wizard.error)
          )
      )

    ~H"""
    <IxwayWeb.DashboardComponents.editor_surface
      id="provider-wizard"
      title={if @wizard[:choose_category], do: "Add a Provider", else: ProvidersWizard.title(@tab)}
      cancel={JS.push("cancel_provider", target: @target)}
      error={@wizard.error && elem(@wizard.error, 1)}
    >
      <div :if={!@wizard[:choose_category]} class="relative overflow-x-auto">
        <ol id="provider-wizard-steps" aria-label="Steps" class="ix-wizard-steps min-w-[32rem]">
          <li
            :for={{number, title} <- ProvidersWizard.steps(@tab)}
            id={"provider-wizard-step-#{number}"}
            class={[number < @wizard.step && "is-done", number == @wizard.step && "is-current"]}
            aria-current={if(number == @wizard.step, do: "step")}
          >
            {title}<span class="sr-only">: {step_note(number, @wizard, @kind)}</span>
          </li>
        </ol>
      </div>
      <p :if={@wizard.step > 1} id="provider-wizard-summary" class="mt-2 text-sm text-muted">
        {Enum.map_join(1..(@wizard.step - 1), " · ", &step_note(&1, @wizard, @kind))}
      </p>

      <div class={[
        "mt-4 grid gap-3",
        @wizard.step > 1 && "lg:grid-cols-[minmax(0,1.7fr)_minmax(0,1fr)]"
      ]}>
        <div class="min-w-0">
          <%= case @wizard.step do %>
            <% 1 -> %>
              <div :if={@wizard[:choose_category]} class="grid gap-2">
                <.link
                  :for={
                    {tab, title, detail} <- [
                      {"local", "Local engine", "Ollama, vLLM or your own endpoint"},
                      {"cloud", "Cloud API", "Use a provider API key"},
                      {"subscriptions", "Subscription", "Connect an existing subscription"}
                    ]
                  }
                  navigate={IxwayWeb.Configure.tab_path("providers", tab, new: "backend")}
                  class="rounded-box border border-base-300 p-3 hover:bg-base-200"
                >
                  <strong class="block">{title}</strong><span class="text-sm text-muted">{detail}</span>
                </.link>
              </div>
              <.wizard_kinds :if={!@wizard[:choose_category]} target={@target} tab={@tab} />
            <% 2 -> %>
              <.wizard_credential
                form={@form}
                kind={@kind}
                wizard={@wizard}
                secrets={@secrets}
                checking={@checking}
                target={@target}
              />
            <% 3 -> %>
              <.wizard_models wizard={@wizard} form={@form} target={@target} />
            <% 4 -> %>
              <div :if={@tab == "subscriptions"} id="subscription-review" class="space-y-2">
                <h3 class="font-display text-base font-bold">{@kind.name}</h3>
                <p class="text-sm">Usage is recorded against your subscription.</p>
                <p class="text-sm text-muted">
                  {if @wizard.params["subscription_policy"]["quota"] == "required",
                    do: "Routing requires a fresh quota reading from Z.AI.",
                    else: "Routing allows requests when remaining quota is unknown."}
                </p>
              </div>
              <.wizard_prices :if={@tab != "subscriptions"} wizard={@wizard} can_price={@can_price} />
          <% end %>
        </div>
        <aside
          :if={@wizard.step > 1 && @will_write}
          id="provider-wizard-will-write"
          aria-label="Pending Changes"
          class="space-y-2 rounded-box border border-base-300 bg-base-100 p-4"
        >
          <h3 class="font-display text-base font-bold">Pending Changes</h3>
          <ul class="space-y-2 text-sm">
            <li :for={{kind, line} <- @will_write} class="flex gap-2">
              <span class={["font-mono", kind == :add && "text-info", kind == :note && "text-muted"]}>
                {if kind == :add, do: "+", else: "·"}
              </span>
              <span>{line}</span>
            </li>
          </ul>
          <p class="border-t border-base-300 pt-2 text-xs text-muted">
            Afterwards, Setup shows this provider as ready and Live tail shows its first request.
          </p>
        </aside>
      </div>

      <div
        :if={@wizard.step > 1}
        class="mt-4 flex flex-wrap justify-end gap-2 border-t border-base-300 pt-3"
      >
        <button
          id="provider-wizard-back"
          type="button"
          phx-click="wizard_back"
          phx-target={@target}
          class="btn btn-ghost btn-sm"
        >
          Back
        </button>
        <button
          :if={@wizard.step == 2}
          id="provider-wizard-check"
          type="submit"
          form="provider-wizard-form"
          disabled={@checking}
          class="btn btn-primary btn-sm"
        >
          {if @checking, do: "Checking…", else: "Check connection"}
        </button>
        <button
          :if={@wizard.step == 2 && @wizard.check && @wizard.check.outcome != :discovered}
          id="provider-wizard-skip-check"
          type="button"
          phx-click="wizard_continue"
          phx-target={@target}
          class="btn btn-outline btn-sm"
        >
          Continue without the model list
        </button>
        <button
          :if={@wizard.step == 3}
          id="provider-wizard-continue"
          type="button"
          phx-click="wizard_continue"
          phx-target={@target}
          class="btn btn-primary btn-sm"
        >
          {if @tab == "subscriptions", do: "Review subscription", else: "Continue to prices"}
        </button>
        {if @wizard.step == 4, do: render_slot(@save)}
      </div>
    </IxwayWeb.DashboardComponents.editor_surface>
    """
  end

  # A refused field is drawn in its error state even when it was never typed in.
  defp used(params, {field, _message}) when is_atom(field) and not is_nil(field),
    do: Map.put_new(params, to_string(field), "")

  defp used(params, _error), do: params

  defp wizard_errors({field, message}) when is_atom(field) and not is_nil(field),
    do: [{field, {message, []}}]

  defp wizard_errors(_error), do: []

  defp step_note(1, %{kind: nil}, _kind), do: "Choose what serves the models"
  defp step_note(1, _wizard, kind), do: kind.name
  defp step_note(2, %{step: step}, _kind) when step < 2, do: "Key or sign-in"

  defp step_note(2, %{check: %{outcome: :discovered, count: count}}, %{
         fields: %{"subscription_policy" => _}
       }),
       do: "#{count} models listed"

  defp step_note(2, %{check: %{outcome: :discovered, count: count}}, _kind),
    do: "connection ✓ · #{count} models"

  defp step_note(2, %{check: %{outcome: _}}, _kind), do: "model list not checked"
  defp step_note(2, _wizard, _kind), do: "Key or sign-in"
  defp step_note(3, %{step: step}, _kind) when step <= 3, do: "Choose what to enable"

  defp step_note(3, %{models: models}, _kind),
    do: "#{Enum.count(models, & &1.enabled)} enabled"

  defp step_note(4, _wizard, %{fields: %{"subscription_policy" => _}}),
    do: "Review subscription allowance"

  defp step_note(4, _wizard, _kind), do: "Review model rates"

  attr :target, :any, required: true

  attr :tab, :string, required: true

  defp wizard_kinds(assigns) do
    ~H"""
    <section id="provider-wizard-kinds" aria-label="Provider kinds" class="space-y-2">
      <p class="text-sm text-muted">
        {if @tab == "subscriptions",
          do: "Which subscription are you connecting?",
          else: "One choice sets the format, the engine and the credential type."}
      </p>
      <div class="grid grid-cols-2 gap-2 sm:grid-cols-3">
        <div :for={kind <- ProvidersWizard.kinds(@tab)} :key={kind.id} class="min-w-0">
          <.link
            :if={kind[:link]}
            id={"provider-kind-#{kind.id}"}
            {kind_link(kind.link, @target)}
            class="ix-provider-tile"
          >
            <.kind_label kind={kind} />
          </.link>
          <button
            :if={!kind[:link]}
            id={"provider-kind-#{kind.id}"}
            type="button"
            phx-click="wizard_kind"
            phx-value-kind={kind.id}
            phx-target={@target}
            class="ix-provider-tile"
          >
            <.kind_label kind={kind} />
          </button>
        </div>
      </div>
      <form
        :if={ProvidersWizard.more_kinds(@tab) != []}
        id="provider-wizard-more"
        phx-change="wizard_kind"
        phx-target={@target}
        class="max-w-sm"
      >
        <.input
          id="provider-kind-more"
          name="kind"
          type="select"
          label="More providers"
          value=""
          prompt="Choose a hosted OpenAI-compatible API…"
          options={Enum.map(ProvidersWizard.more_kinds(@tab), &{&1.name, &1.id})}
        />
      </form>
      <p class="text-sm text-muted">
        {if @tab == "subscriptions",
          do: "Connect another subscription endpoint with",
          else: "For resource groups, telemetry or subscription allowances, use"}
        <button
          id="new-provider-all-fields"
          type="button"
          phx-click="new_provider"
          phx-target={@target}
          class="link"
        >
          All fields
        </button>.
      </p>
    </section>
    """
  end

  defp kind_link(:chatgpt, target),
    do: %{
      patch: IxwayWeb.Configure.tab_path("providers", "subscriptions", new: "chatgpt"),
      "phx-click": JS.push("cancel_provider", target: target)
    }

  defp kind_link(:topology, _target),
    do: %{
      navigate: IxwayWeb.Configure.tab_path("instance", "topology") <> "#setting-gateway-topology"
    }

  attr :kind, :map, required: true

  # Providers are named in text. Their logos are their owners' trademarks,
  # and several brand policies forbid use without permission.
  defp kind_label(assigns) do
    ~H"""
    <span aria-hidden="true" class="ix-provider-mark">
      <.icon
        name={if @kind.id == "topology", do: "hero-arrow-down-tray", else: "hero-arrows-right-left"}
        class="size-6"
      />
    </span>
    <span class="min-w-0 wrap-anywhere">{@kind.name}</span>
    """
  end

  attr :form, :any, required: true
  attr :kind, :map, required: true
  attr :wizard, :map, required: true
  attr :secrets, :list, required: true
  attr :checking, :boolean, required: true
  attr :target, :any, required: true

  defp wizard_credential(assigns) do
    assigns =
      assign(assigns,
        sources: credential_sources(assigns.kind),
        provider_secrets: for(s <- assigns.secrets, s.purpose == "provider", do: {s.name, s.name})
      )

    ~H"""
    <.form
      for={@form}
      id="provider-wizard-form"
      phx-change="wizard_change"
      phx-submit="wizard_check"
      phx-target={@target}
      class="grid gap-3 sm:grid-cols-2"
    >
      <p :if={@kind[:hint]} class="sm:col-span-2 text-sm text-muted">{@kind.hint}</p>
      <.input field={@form[:id]} label="Name" required />
      <.input
        field={@form[:label]}
        label="Label"
        maxlength="80"
        placeholder="e.g. Codex — work"
      />
      <p class="sm:col-span-2 -mt-2 text-xs text-muted">
        The label is shown beside the ID. Routing, prices and history keep using the ID.
      </p>
      <div :if={@kind.id == "cloudflare_workers_ai"}>
        <.input
          field={@form[:account_id]}
          label="Cloudflare Account ID"
          required
          pattern="[a-fA-F0-9]{32}"
          maxlength="32"
          class="input w-full font-mono"
        />
        <.info label="About Workers AI credentials">
          Uses the account-scoped Workers AI API; no Worker deployment is needed.
          Use an API token with Workers AI Read and Edit permissions.
        </.info>
      </div>
      <.input
        :if={@kind.id != "cloudflare_workers_ai"}
        field={@form[:base_url]}
        label="Endpoint URL"
        required={@kind[:endpoint] == :required}
        placeholder={
          @kind[:placeholder] ||
            if(@kind[:endpoint] == :required, do: "http://host:port", else: "Provider default")
        }
        class="input w-full font-mono"
      />
      <p
        :if={@kind[:location] == "local"}
        id="provider-wizard-compose-host"
        class="sm:col-span-2 -mt-2 text-xs text-muted"
      >
        Under Docker Compose, <span class="font-mono">localhost</span>
        is the ixway container. For an engine on your machine, use
        <span class="font-mono">host.docker.internal</span> (Docker Desktop) or the host's address.
      </p>
      <p
        :if={@kind[:fields]["api_prefix"] not in [nil, ""]}
        id="provider-wizard-api-prefix"
        class="sm:col-span-2 -mt-2 text-xs text-muted"
      >
        Requests go to <span class="font-mono">{@kind.fields["api_prefix"]}</span>
        under this URL, so the documented API base works here as typed.
      </p>
      <div :if={@sources != []} class="sm:col-span-2">
        <.input
          field={@form[:auth]}
          id="provider-wizard-auth"
          type="select"
          label="Credential"
          options={@sources}
        />
      </div>
      <div :if={@form[:auth].value == "new_secret"} class="grid gap-3 sm:col-span-2 sm:grid-cols-2">
        <.input
          field={@form[:credential]}
          type="password"
          label={if @kind[:hint], do: @kind.sub, else: "Provider key or token"}
          value=""
          autocomplete="new-password"
          placeholder={if(@wizard[:credential_held], do: "Kept from before · type to replace")}
        />
        <.input
          field={@form[:credential_name]}
          label="Save as"
          placeholder={"provider.#{@form[:id].value || "name"}…"}
        />
        <p class="text-xs text-muted sm:col-span-2">
          Stored encrypted in the vault; paste the raw key only.
          <.link
            href={Ixway.Docs.url("providers-and-models#credentials")}
            target="_blank"
            class="link"
          >Credentials</.link>
        </p>
      </div>
      <div :if={@form[:auth].value == "secret"} class="sm:col-span-2">
        <Controls.field_picker
          field={@form[:secret]}
          value={@form[:secret].value || ""}
          label="Saved credential"
          prompt="Choose a saved credential"
          options={@provider_secrets}
        />
      </div>
      <div :if={@form[:auth].value == "env"} class="sm:col-span-2">
        <.input
          field={@form[:credential_env]}
          label="Environment variable"
          placeholder="ANTHROPIC_API_KEY"
          class="input w-full font-mono"
        />
        <p class="text-xs text-muted">Set on every node; enter its name, not its value.</p>
      </div>
      <p :if={@form[:auth].value == "provider"} class="text-sm text-muted sm:col-span-2">
        Signs in with the server's own provider credentials, such as AWS or Google application credentials.
      </p>
      <p :if={@form[:auth].value == "none"} class="text-sm text-muted sm:col-span-2">
        Sends no credential. For a server that accepts unauthenticated requests.
      </p>
      <div
        :if={@wizard.check}
        id="provider-wizard-check-result"
        role={if(@wizard.check.outcome == :failed, do: "alert", else: "status")}
        class={[
          "alert alert-soft text-sm sm:col-span-2",
          if(@wizard.check.outcome == :discovered, do: "alert-success", else: "alert-warning")
        ]}
      >
        {check_text(@wizard.check, @kind)}
      </div>
    </.form>
    """
  end

  defp credential_sources(%{auth: "provider"}), do: []

  defp credential_sources(%{auth: "none"}),
    do: [
      {"No authentication", "none"},
      {"Store a new key", "new_secret"},
      {"Saved credential", "secret"},
      {"Environment variable", "env"}
    ]

  # Any endpoint of your own may accept requests without a credential.
  defp credential_sources(%{endpoint: :required}),
    do: [
      {"Store a new key", "new_secret"},
      {"Saved credential", "secret"},
      {"Environment variable", "env"},
      {"No authentication", "none"}
    ]

  defp credential_sources(_kind),
    do: [
      {"Store a new key", "new_secret"},
      {"Saved credential", "secret"},
      {"Environment variable", "env"}
    ]

  defp check_text(%{outcome: :discovered, count: count}, %{fields: %{"subscription_policy" => _}}),
       do: "The provider listed #{count} models. Confirm your plan covers the models you select."

  defp check_text(%{outcome: :discovered, count: count}, _kind),
    do: "Connection ✓ · the provider listed #{count} models."

  defp check_text(%{warning: warning}, _kind), do: warning

  attr :wizard, :map, required: true
  attr :form, :any, required: true
  attr :target, :any, required: true

  defp wizard_models(assigns) do
    shown = ProvidersWizard.shown_models(assigns.wizard)
    hidden = length(assigns.wizard.models) - length(shown)

    assigns =
      assign(assigns,
        following: ProvidersWizard.following?(assigns.wizard.params),
        shown: shown,
        hidden: hidden,
        any_enabled: Enum.any?(assigns.wizard.models, & &1.enabled),
        any_shown_off: Enum.any?(shown, fn {m, _} -> not m.enabled end),
        model_prices: assigns.wizard[:model_prices] || %{},
        price_basis: price_basis(assigns.wizard)
      )

    ~H"""
    <section
      id="provider-wizard-models"
      aria-label="Discovered models"
      class="overflow-hidden rounded-box border border-base-300 bg-base-100"
    >
      <.form
        :if={ProvidersWizard.can_follow?(@wizard.params)}
        for={@form}
        id="provider-wizard-model-selection"
        phx-change="wizard_change"
        phx-target={@target}
        class="p-4"
      >
        <.input
          field={@form[:follow_catalogue]}
          type="select"
          label="Models to serve"
          options={[{"Follow the provider catalogue", "true"}, {"Choose specific models", "false"}]}
        />
        <p :if={@following} class="text-sm text-muted">
          New generation models become available automatically. Retired models leave the gateway listing.
        </p>
      </.form>
      <div
        :if={!@following}
        class="flex flex-wrap items-center gap-2 border-b border-base-300 px-4 py-3"
      >
        <div class="grow">
          <h3 class="font-display text-base font-bold">
            Discovered Models · {length(@wizard.models)}
          </h3>
          <p class="text-sm text-muted">
            {if @wizard.params["subscription_policy"],
              do: "Choose the models covered by your subscription.",
              else: "Quality class is suggested from published benchmarks; change it if you disagree."}
          </p>
        </div>
        <%!-- Both actions whenever both would change something --%>
        <div :if={@wizard.models != []} class="flex flex-wrap gap-2">
          <button
            :if={@any_enabled}
            id="provider-wizard-disable-all"
            type="button"
            phx-click="wizard_disable_all"
            phx-target={@target}
            class="btn btn-outline btn-sm"
          >
            Disable all
          </button>
          <button
            :if={@any_shown_off}
            id="provider-wizard-enable-all"
            type="button"
            phx-click="wizard_enable_all"
            phx-target={@target}
            class="btn btn-outline btn-sm"
          >
            {if @hidden > 0, do: "Enable #{length(@shown)} shown", else: "Enable all"}
          </button>
        </div>
      </div>
      <.form
        :if={!@following and @wizard.models != []}
        for={%{}}
        as={:models}
        id="provider-wizard-model-form"
        phx-change="wizard_models"
        phx-target={@target}
      >
        <%!-- Every row is the same grid, sized by the picker's own
             width, so the toggle and quality selector keep their columns
             whatever the ID's length. A narrow picker gives the selector a
             line of its own; the rates always take the full width under the ID. --%>
        <div class="@container">
          <div
            :for={{model, index} <- @shown}
            id={"provider-wizard-model-#{index}"}
            class="grid grid-cols-[auto_minmax(0,1fr)] items-center gap-x-3 gap-y-1 border-b border-base-300 px-4 py-2 @lg:grid-cols-[auto_minmax(0,1fr)_auto]"
          >
            <Controls.toggle
              id={"provider-wizard-model-#{index}-enabled"}
              name={"models[#{index}][enabled]"}
              checked={model.enabled}
              aria-label={"Enable #{model.id}"}
              aria-describedby={"provider-wizard-model-#{index}-price"}
            />
            <label
              for={"provider-wizard-model-#{index}-enabled"}
              class="min-w-0 font-mono text-sm [overflow-wrap:anywhere]"
            >
              {model.id}<span :if={model.note} class="ml-2 font-sans text-xs text-muted">{model.note}</span>
            </label>
            <div class="col-[1/3] row-start-3 @lg:col-[3/4] @lg:row-start-1">
              <Controls.segmented
                id={"provider-wizard-model-#{index}-class"}
                name={"models[#{index}][class]"}
                value={model.class}
                aria-label={"Quality class of #{model.id}"}
                options={[{"—", ""} | ProvidersModels.classes()]}
              />
            </div>
            <div class="col-[2/3] row-start-2 min-w-0 @lg:col-[2/4]">
              <.model_price
                id={"provider-wizard-model-#{index}-price"}
                price={@model_prices[model.id]}
                basis={@price_basis}
              />
            </div>
          </div>
        </div>
      </.form>
      <p
        :if={!@following and @hidden > 0}
        id="provider-wizard-hidden-note"
        class="px-4 py-2 text-sm text-muted"
      >
        {@hidden} more · older snapshots hidden. Disable all clears them too; enabling one means showing it first ·
        <button
          id="provider-wizard-show-all"
          type="button"
          phx-click="wizard_show_all"
          phx-target={@target}
          class="link"
        >
          Show all {length(@wizard.models)}
        </button>
      </p>
      <div :if={!@following and @wizard.models == []} class="space-y-2 p-4">
        <p class="text-sm text-muted">
          Nothing was listed. Enter the exact model IDs this provider serves.
        </p>
        <.form
          for={@form}
          id="provider-wizard-typed-models"
          phx-change="wizard_change"
          phx-target={@target}
        >
          <.input field={@form[:models]} label="Model IDs" placeholder="one-id, another-id" />
        </.form>
      </div>
    </section>
    """
  end

  # What the rates beside a picker row are: a local engine's declared rate, an
  # API-equivalent for a subscription (not a per-token charge), or the
  # catalogue's reference price.
  defp price_basis(%{params: %{"location" => "local"}}), do: "local rate"

  defp price_basis(%{params: %{"subscription_policy" => _}}),
    do: "API equivalent, not charged per token"

  defp price_basis(_wizard), do: "catalogue reference"

  attr :id, :string, required: true
  attr :price, :any, required: true
  attr :basis, :string, required: true

  # A picker row's labeled rates, the ones the Prices step shows.
  defp model_price(%{price: {:priced, row}} = assigns) do
    assigns = assign(assigns, row: row)

    ~H"""
    <p id={@id} class="text-xs text-muted">
      <span class="whitespace-nowrap">Input {per_million(@row.input)}</span>
      · <span class="whitespace-nowrap">Output {per_million(@row.output)}</span>
      · <span class="whitespace-nowrap">USD, {@basis}</span>
    </p>
    """
  end

  defp model_price(%{price: {:banded, row}} = assigns) do
    assigns = assign(assigns, row: row)

    ~H"""
    <div id={@id} class="text-xs text-muted">
      <p :for={band <- @row.bands}>
        {band.label} input tokens:
        <span class="whitespace-nowrap">Input {per_million(band.input)}</span>
        · <span class="whitespace-nowrap">Output {per_million(band.output)}</span>
      </p>
      <p>USD, {@basis} · priced by request length, so unpriced until you add a route tariff</p>
    </div>
    """
  end

  defp model_price(%{price: {:unpriced, row}} = assigns) do
    assigns = assign(assigns, row: row)

    ~H"""
    <p id={@id} class="text-xs text-warning">Unpriced · {@row.reason}</p>
    """
  end

  defp model_price(assigns) do
    ~H"""
    <p id={@id} class="text-xs text-muted">Unpriced · no price lookup for this provider</p>
    """
  end

  # One labeled rate with its unit; a missing side reads unpriced, never $0.
  defp per_million(nil), do: "unpriced"
  defp per_million(rate), do: rate_text(rate) <> " / 1M tokens"

  attr :wizard, :map, required: true
  attr :can_price, :boolean, required: true

  defp wizard_prices(assigns) do
    ~H"""
    <section
      id="provider-wizard-prices"
      aria-label="Prices"
      class="overflow-hidden rounded-box border border-base-300 bg-base-100"
    >
      <div class="border-b border-base-300 px-4 py-3">
        <h3 class="font-display text-base font-bold">
          {if @wizard.prices[:local], do: "Local inference pricing", else: "Catalogue Prices"}
        </h3>
        <p :if={@wizard.prices[:local]} class="text-sm text-muted">
          Without a declared token rate, local requests are {Ixway.Pricing.UndeclaredPrice.describe(
            :local,
            @wizard.prices.policy
          )}. Set rates or the policy in Model Pricing.
        </p>
        <p :if={!@wizard.prices[:local]} class="text-sm text-muted">
          Refresh loads prices for this provider only. Missing prices stay unpriced.
          <.link href={Ixway.Docs.url("pricing")} target="_blank" class="link">Pricing</.link>
        </p>
      </div>
      <p
        :if={not @can_price and !@wizard.prices[:local]}
        id="provider-wizard-prices-refused"
        class="px-4 py-3 text-sm text-warning"
      >
        Loading prices needs Pricing configuration; until then these models stay unpriced.
      </p>
      <%!-- sort: none — the models chosen on the previous step, in that order --%>
      <%!-- drill: none — a preview of the rates this save would load, before the models exist --%>
      <table id="provider-wizard-price-table" class="table table-sm">
        <thead>
          <tr>
            <th>Model</th><th>Price in / out · 1M</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={price <- @wizard.prices.priced} id={"provider-wizard-price-#{price.id}"}>
            <td class="font-mono text-xs">{price.id}</td>
            <td class="font-mono text-xs">{rate_text(price.input)} / {rate_text(price.output)}</td>
          </tr>
          <tr
            :for={banded <- Map.get(@wizard.prices, :banded, [])}
            id={"provider-wizard-price-#{banded.id}"}
          >
            <td class="font-mono text-xs">{banded.id}</td>
            <td class="text-xs">
              <.band_schedule id={"provider-wizard-bands-#{banded.id}"} row={banded} />
            </td>
          </tr>
          <tr :for={unpriced <- @wizard.prices.unpriced} id={"provider-wizard-price-#{unpriced.id}"}>
            <td class="font-mono text-xs">{unpriced.id}</td>
            <td class="text-xs text-warning">unpriced · {unpriced.reason}</td>
          </tr>
        </tbody>
      </table>
    </section>
    """
  end

  attr :id, :string, required: true
  attr :row, :map, required: true

  # A published context-length schedule, one line per band so the two
  # compare at a glance. A reference only: no pair is loaded for it, and a
  # settled total needs a route tariff.
  defp band_schedule(assigns) do
    ~H"""
    <div id={@id} class="space-y-1">
      <div class="grid grid-cols-[auto_repeat(4,minmax(0,auto))] gap-x-3 font-mono">
        <span class="font-sans text-muted">Input tokens</span>
        <span class="font-sans text-muted">Input</span>
        <span class="font-sans text-muted">Output</span>
        <span class="font-sans text-muted">Cache read</span>
        <span class="font-sans text-muted">Cache write</span>
        <%= for band <- @row.bands do %>
          <span class="font-sans">{band.label}</span>
          <span>{rate_text(band.input)}</span>
          <span>{rate_text(band.output)}</span>
          <span>{rate_text(band.cache_read)}</span>
          <span>{rate_text(band.cache_write)}</span>
        <% end %>
      </div>
      <p class="text-muted">
        Standard processing · USD per 1M tokens · each band prices the whole request.
      </p>
      <p class="text-muted">
        A published reference, not loaded: unpriced until you
        <.link href={IxwayWeb.PricingNote.tariffs_path()} class="link">add a route tariff</.link>
        after saving.
      </p>
    </div>
    """
  end

  @doc """
  One side of an "In / out · 1M" pair: the exact per-million rate without
  its unit, which the column header carries. `—` when there is none.
  """
  @spec rate_text(rate :: Decimal.t() | number() | nil) :: String.t()
  def rate_text(rate), do: Metric.rate(rate, unit: false)
end
