defmodule Ixway.Observe.AIBOM.Withhold do
  @moduledoc """
  A bill as an exported file carries it by default: every loopback or
  private host replaced by a placeholder that keeps its scope, so a reader
  still sees that an internal endpoint or data flow exists, never which.

  Four places name a host: a backend `:service`'s `endpoint` fact (a
  self-hosted engine's internal hostname), an `:mcp_server`'s `endpoints`
  (reported by the harness) and `declared_endpoints` (declared to a
  provider, ADR-0296), and a `:data_flow` destination, whose name is its
  host. An origin is withheld as `urn:ixway:withheld-host:<scope>`, still a
  valid CycloneDX endpoint IRI; a destination is renamed `<scope> host
  (withheld)`. Each withheld field is listed as an unknown with the reason
  `withheld_from_export`, so a reader can tell a value the file leaves out
  from one Ixway does not know. The document records the policy
  (`internal_hosts: :withheld`) and how many components it touched.

  Free text can name a host too: a model profile's `source_ref` or a model
  card's `evidence_ref`, a revision, a requested model, an application's
  name or release. Any fact value, name or version holding a URL whose host
  is loopback or private becomes the same placeholder, listed unknown under
  its own field (`scrub/1`); an id built from such a name is renamed as
  below. A value with no URL, or a public one, is unchanged.

  ## Ids

  Ids do not leak a withheld name either. A destination's id is built from
  its host, and a provider-reached MCP server's from an unkeyed digest of
  the origin it was declared at, which anyone could confirm by hashing a
  guess. Both become `…:withheld-<scope>-<16 hex>`, the hex being an
  HMAC-SHA-256 of the original id under a key derived from this
  installation's `secret_key_base` (domain `ixway/aibom/withheld-id/v1`), and
  every relationship, unknown and tool id that named the old id follows.

  So the same host gets the same id in every export from this installation,
  and two bills can be diffed, while someone holding only exported files
  cannot test a guessed hostname against an id without the installation's
  secret. Ids differ between installations, and change if `secret_key_base`
  is rotated. An unkeyed hash was rejected because an internal hostname is
  guessable; numbering in the bill's order, the earlier rule, was not
  stable across exports.

  Scope is `Ixway.Observe.NetworkTargets.Address.scope/1`, the rule the
  Network and MCP pages draw. The page itself shows the names; only an
  export that asks to include them restores them.
  """

  alias Ixway.Observe.AIBOM.{Components, Sources}
  alias Ixway.Observe.NetworkTargets.Address

  @withheld ~w(loopback private)
  @domain "ixway/aibom/withheld-id/v1"

  @doc "Whether a scope is withheld from an exported file by default."
  @spec withheld_scope?(scope :: String.t() | nil) :: boolean()
  def withheld_scope?(scope), do: scope in @withheld

  @doc "The placeholder an origin at `scope` is exported as."
  @spec placeholder(scope :: String.t()) :: String.t()
  def placeholder(scope), do: "urn:ixway:withheld-host:" <> scope

  @doc """
  `report` with every loopback and private host withheld. The document
  records `internal_hosts: :withheld` and `withheld_hosts`, the number of
  components a withheld host touched; anything else in it, and the totals,
  is unchanged.

  `opts[:key]` replaces the installation key (tests); default
  `installation_key/0`.
  """
  @spec hosts(report :: map(), opts :: keyword()) :: map()
  def hosts(%{components: components} = report, opts \\ []) do
    key = Keyword.get_lazy(opts, :key, &installation_key/0)

    {components, {renames, unknowns}} =
      Enum.map_reduce(components, {%{}, []}, fn c, acc ->
        {c, acc} = component(c, acc, key)
        free_text(c, acc, key)
      end)

    touched = unknowns |> Enum.map(& &1.subject) |> Enum.uniq() |> length()

    # The operator's declarations about the bill itself (ADR-0297): an
    # organization's or evidence's URL on an internal host is withheld too.
    {declarations, declaration_scopes} = scrub(Map.get(report.document, :declarations))

    unknowns =
      case declaration_scopes do
        [] -> unknowns
        [scope | _] -> [declarations_withheld(scope) | unknowns]
      end

    %{
      report
      | document:
          Map.merge(report.document, %{
            internal_hosts: :withheld,
            withheld_hosts: touched,
            declarations: declarations
          }),
        components:
          Enum.map(components, &%{rename_server_fact(&1, renames) | id: rename(&1.id, renames)}),
        relationships:
          Enum.map(report.relationships, fn r ->
            %{r | from: rename(r.from, renames), to: rename(r.to, renames)}
          end),
        unknowns:
          (report.unknowns ++ unknowns)
          |> Enum.map(&%{&1 | subject: rename(&1.subject, renames)})
          |> Enum.uniq()
          |> Enum.sort_by(&{subject_order(&1.subject), &1.field})
    }
  end

  @doc """
  The key withheld ids are derived under: an HMAC of this installation's
  `secret_key_base` over a fixed domain, so the export never uses the root
  secret itself and no other use of it can collide with this one.
  """
  @spec installation_key() :: binary()
  def installation_key do
    secret =
      :ixway
      |> Application.fetch_env!(IxwayWeb.Endpoint)
      |> Keyword.fetch!(:secret_key_base)

    :crypto.mac(:hmac, :sha256, secret, @domain)
  end

  @doc """
  The id a withheld subject takes: `<prefix>:withheld-<scope>-<16 hex>`,
  the hex an HMAC-SHA-256 of `subject` (its original id) under `key`.
  """
  @spec withheld_id(prefix :: String.t(), scope :: String.t(), subject :: String.t(), binary()) ::
          String.t()
  def withheld_id(prefix, scope, subject, key) do
    <<digest::binary-size(8), _rest::binary>> = :crypto.mac(:hmac, :sha256, key, subject)
    Components.id(prefix, ["withheld-#{scope}-#{Base.encode16(digest, case: :lower)}"])
  end

  defp component(%{kind: :data_flow, facts: %{scope: %{value: scope}}} = c, acc, key)
       when scope in @withheld do
    new_id = withheld_id("data_flow:host", scope, c.id, key)

    acc =
      acc
      |> rename_id(c.id, new_id)
      |> withheld(
        c.id,
        :host,
        "this destination is a #{scope} host; the file leaves its name out"
      )

    {%{c | id: new_id, name: scope <> " host (withheld)"}, acc}
  end

  defp component(%{kind: :service, facts: %{endpoint: %{value: origin} = fact}} = c, acc, _key)
       when is_binary(origin) do
    case withhold(origin) do
      ^origin ->
        {c, acc}

      placeholder ->
        acc =
          withheld(
            acc,
            c.id,
            :endpoint,
            "the backend's endpoint is a #{scope_of(placeholder)} host; the file leaves it out"
          )

        {put_in(c.facts.endpoint, %{fact | value: placeholder}), acc}
    end
  end

  defp component(%{kind: :mcp_server, facts: facts} = c, acc, key) do
    {c, withheld?} =
      Enum.reduce([:endpoints, :declared_endpoints], {c, false}, fn field, {c, any?} ->
        case c.facts do
          %{^field => %{value: origins} = fact} ->
            endpoints = origins |> Enum.map(&withhold/1) |> Enum.uniq()
            {put_in(c.facts[field], %{fact | value: endpoints}), any? or endpoints != origins}

          _none ->
            {c, any?}
        end
      end)

    acc =
      if withheld?,
        do:
          withheld(
            acc,
            c.id,
            :server_url,
            "the server's address is a loopback or private host; the file leaves it out"
          ),
        else: acc

    scopes = get_in(facts, [:declared_scopes, :value]) || []

    case Enum.find(scopes, &withheld_scope?/1) do
      nil -> {c, acc}
      scope -> {c, rekey_server(acc, c.id, scope, key)}
    end
  end

  defp component(c, acc, _key), do: {c, acc}

  ## Free text

  # Text an operator or client supplied and Ixway passes on as it is: a
  # model profile's `source_ref` and revision, a model card's
  # `evidence_ref`, a backend's deployment revision, a requested model, an
  # application's name, release and environments, a declared connector id
  # or server name. Any of them can hold a URL. Every fact value (strings in
  # lists, and map keys and values) and a component's name and version are
  # read for URLs; one whose host is loopback or private makes the whole
  # value the placeholder, as an origin would be. A value with no URL, or
  # only public ones, is unchanged. The facts handled above keep their own
  # fields.
  @handled %{service: [:endpoint], mcp_server: [:endpoints, :declared_endpoints]}

  defp free_text(c, acc, key) do
    handled = Map.get(@handled, c.kind, [])

    {facts, acc} =
      Enum.map_reduce(c.facts, acc, fn {field, fact}, acc ->
        if field in handled, do: {{field, fact}, acc}, else: scrub_fact(c.id, field, fact, acc)
      end)

    {name, name_scopes} = scrub(c.name)
    {version, version_scopes} = scrub(c.version)

    withheld =
      for {field, text, [scope | _]} <- [
            {:name, c.name, name_scopes},
            {:version, c.version, version_scopes}
          ],
          do: {field, text, scope}

    acc =
      Enum.reduce(withheld, acc, fn {field, _text, scope}, acc ->
        text_withheld(acc, c.id, field, scope)
      end)

    acc =
      case withheld do
        [] -> acc
        [{_field, _text, scope} | _] -> rekey_text(acc, c, withheld, scope, key)
      end

    {%{c | facts: Map.new(facts), name: name, version: version}, acc}
  end

  # A fact's value, and the reference its evidence cites (an operator's
  # declaration, ADR-0297): a URL on an internal host in either is withheld.
  defp scrub_fact(id, field, %{value: value} = fact, acc) do
    {fact, scopes} =
      case scrub(value) do
        {_same, []} -> {fact, []}
        {scrubbed, scopes} -> {%{fact | value: scrubbed}, scopes}
      end

    {fact, scopes} =
      case fact do
        %{evidence: %{ref: ref} = evidence} when is_binary(ref) ->
          case scrub(ref) do
            {_same, []} -> {fact, scopes}
            {scrubbed, more} -> {%{fact | evidence: %{evidence | ref: scrubbed}}, scopes ++ more}
          end

        _none ->
          {fact, scopes}
      end

    case scopes do
      [] -> {{field, fact}, acc}
      [scope | _] -> {{field, fact}, text_withheld(acc, id, field, scope)}
    end
  end

  defp text_withheld(acc, subject, field, scope),
    do: withheld(acc, subject, field, "it names a #{scope} host in a URL; the file leaves it out")

  # An id built from a withheld name or release (an application's id holds
  # both) is renamed as a destination's is; an MCP server's key, which its
  # tools' ids carry, is renamed instead.
  defp rekey_text(acc, %{kind: :mcp_server, id: id}, _withheld, scope, key),
    do: rekey_server(acc, id, scope, key)

  defp rekey_text({renames, _unknowns} = acc, c, withheld, scope, key) do
    in_id? =
      Enum.any?(withheld, fn {_field, text, _scope} ->
        String.contains?(c.id, URI.encode_www_form(text))
      end)

    if in_id? and not Map.has_key?(renames, {:id, c.id}),
      do: rename_id(acc, c.id, withheld_id(id_prefix(c), scope, c.id, key)),
      else: acc
  end

  defp id_prefix(%{kind: :client, facts: %{client_type: %{value: type}}}), do: "client:" <> type
  defp id_prefix(%{kind: :data_flow}), do: "data_flow:host"
  defp id_prefix(%{kind: kind}), do: Atom.to_string(kind)

  # Schemes whose authority is a network host. `hf://owner/name` and `pkg:`
  # references name a repository, not a host, and are left alone.
  @url ~r{\b(?:https?|wss?|ftps?|sftp|ssh|git|grpcs?)://[^\s/?#"'<>\\]+}i

  @doc """
  `value` with every string that holds a URL on a loopback or private host
  replaced by `placeholder/1` of that host's scope, walking lists and maps,
  and the scopes it withheld: empty when it changed nothing.
  """
  @spec scrub(value :: term()) :: {term(), [String.t()]}
  def scrub(text) when is_binary(text) do
    case text_scope(text) do
      nil -> {text, []}
      scope -> {placeholder(scope), [scope]}
    end
  end

  def scrub(list) when is_list(list) do
    {values, scopes} = list |> Enum.map(&scrub/1) |> Enum.unzip()
    {values, List.flatten(scopes)}
  end

  def scrub(map) when is_map(map) and not is_struct(map) do
    Enum.reduce(map, {%{}, []}, fn {k, v}, {acc, scopes} ->
      {k, key_scopes} = scrub(k)
      {v, value_scopes} = scrub(v)
      {Map.update(acc, k, v, &merge_value(&1, v)), scopes ++ key_scopes ++ value_scopes}
    end)
  end

  def scrub(value), do: {value, []}

  # Two withheld keys of one scope land on one placeholder: their counts add.
  defp merge_value(a, b) when is_integer(a) and is_integer(b), do: a + b
  defp merge_value(a, _b), do: a

  defp text_scope(text) do
    @url
    |> Regex.scan(text)
    |> Enum.find_value(fn [url] ->
      scope = url |> Sources.host() |> host_scope()
      if withheld_scope?(scope), do: scope
    end)
  end

  defp host_scope(nil), do: nil

  defp host_scope(host),
    do: host |> String.trim_leading("[") |> String.trim_trailing("]") |> Address.scope()

  # A tool names the server it belongs to by key where the provider reached
  # it; a renamed key is renamed there too.
  defp rename_server_fact(%{facts: %{mcp_server: %{value: server} = fact}} = c, renames)
       when is_binary(server) do
    case Map.fetch(renames, {:key, URI.encode_www_form(server)}) do
      {:ok, new_key} -> put_in(c.facts.mcp_server, %{fact | value: URI.decode_www_form(new_key)})
      :error -> c
    end
  end

  defp rename_server_fact(c, _renames), do: c

  defp withhold(origin) do
    scope = origin |> Sources.host() |> Address.scope()
    if withheld_scope?(scope), do: placeholder(scope), else: origin
  end

  defp scope_of("urn:ixway:withheld-host:" <> scope), do: scope

  # A server's id is `mcp_server:<key>`, and each of its tools' ids carries
  # the same encoded key, so the key itself is what is renamed.
  defp rekey_server({renames, unknowns}, id, scope, key) do
    new_id = withheld_id("mcp_server", scope, id, key)
    old_key = String.replace_prefix(id, "mcp_server:", "")
    new_key = String.replace_prefix(new_id, "mcp_server:", "")
    {Map.put(renames, {:key, old_key}, new_key), unknowns}
  end

  defp rename_id({renames, unknowns}, id, new_id),
    do: {Map.put(renames, {:id, id}, new_id), unknowns}

  defp withheld({renames, unknowns}, subject, field, detail) do
    unknown = %{subject: subject, field: field, reason: :withheld_from_export, detail: detail}
    {renames, [unknown | unknowns]}
  end

  defp declarations_withheld(scope),
    do: %{
      subject: :document,
      field: :declarations,
      reason: :withheld_from_export,
      detail: "a declaration names a #{scope} host in a URL; the file leaves it out"
    }

  defp rename(:document, _renames), do: :document

  defp rename(id, renames) do
    case Map.fetch(renames, {:id, id}) do
      {:ok, new_id} ->
        new_id

      :error ->
        Enum.reduce(renames, id, fn
          {{:key, old}, new}, id -> String.replace(id, old, new)
          {{:id, _old}, _new}, id -> id
        end)
    end
  end

  defp subject_order(:document), do: ""
  defp subject_order(id), do: id
end
