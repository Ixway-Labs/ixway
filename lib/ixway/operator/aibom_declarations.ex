defmodule Ixway.Operator.AIBOMDeclarations do
  @moduledoc """
  The operator's declarations the AI bill of materials cites (ADR-0297):
  what Ixway cannot observe and the operator can state about third parties.
  Ixway neither uses nor checks them; the bill marks each fact it takes from
  them with the basis `declared`.

  Two settings, both edited on Settings › Data & Privacy and written under
  `configure_privacy` (owners and security administrators):

    * `aibom.document`: the organization that answers for the bill (a name
      and an optional URL, never a person or a contact), the subject system
      the bill describes (name, version, intended use, description), the
      default sharing marking (`default_tlp`) and, keyed by the application
      name requests assert, an application's supplier or licence.
    * `aibom.suppliers`: keyed by backend id, what the operator states about
      that backend's supplier: hosting region, data retention, training use,
      data classification, the supplier organization of a self-hosted
      backend, and its terms or licence with optional per-model overrides.
      Each carries its own evidence. `bound` records, when the declaration
      was saved, the backend's provider and endpoint origin, so a bill can
      tell a declaration made for a backend since reconfigured.

  A declaration is kept when its backend is deleted, and still applies to
  that backend's historical component. Nothing here is read on the request
  path: a bill reads both settings when it is assembled.

  ## Evidence

  `evidence` is `{"ref", "as_of"}`, at least one of them: `ref` is an
  `https` URL (no user information, no credential-named query parameter) or
  a document id, and `as_of` an ISO date no later than today. Evidence older
  than twelve months is stale (`stale?/2`): still listed, and still
  answering for its field.

  ## Refused everywhere

  Anything shaped like an email address, in any key or value of either
  document: the bill names no person. Strings are bounded (names 200 bytes,
  summaries and notes 500, descriptions 2,000, references 512, the model
  card's limits), and every object is closed to keys it does not declare.
  """

  alias Ixway.Gateway.Backend
  alias Ixway.Observe.AIBOM.Sources
  alias Ixway.Operator.Settings

  @tlp ~w(CLEAR GREEN AMBER AMBER_AND_STRICT RED)
  @training ~w(no_training opt_out may_train unknown)
  @classifications ~w(public internal confidential restricted)

  @name 200
  @short 128
  @summary 500
  @long 2_000
  @ref 512
  @max_entries 500
  @max_days 36_500

  @region ~r/\A[a-z0-9-]{2,32}\z/
  @email ~r/[^\s@<>()"',;:]+@[^\s@<>()"',;:]+\.[A-Za-z]{2,}/
  @document_id ~r/\A[A-Za-z0-9][A-Za-z0-9._:\/#-]{0,127}\z/
  @credential_param ~r/key|token|secret|passw|signature|\Asig\z|auth|credential|session|cookie/i

  @type document :: map()
  @type suppliers :: %{optional(String.t()) => map()}

  @doc "The CycloneDX 1.7 sharing markings (`metadata.distributionConstraints.tlp`)."
  @spec tlp_values() :: [String.t()]
  def tlp_values, do: @tlp

  @doc "The marking a bill carries when nothing is declared."
  @spec default_tlp() :: String.t()
  def default_tlp, do: "AMBER"

  @doc "Training-use statements a supplier declaration accepts."
  @spec training_uses() :: [String.t()]
  def training_uses, do: @training

  @doc "Data classifications the editor offers; any bounded string is accepted."
  @spec classifications() :: [String.t()]
  def classifications, do: @classifications

  @doc """
  The two declaration documents in force: `%{document: map(), suppliers:
  map()}`, read authoritatively (never on the gateway request path).
  """
  @spec current() :: %{document: document(), suppliers: suppliers()}
  def current do
    values = Settings.current_values(["aibom.document", "aibom.suppliers"])
    %{document: values["aibom.document"] || %{}, suppliers: values["aibom.suppliers"] || %{}}
  end

  @doc """
  What a supplier declaration is bound to: the backend's logical provider and
  endpoint origin as configured now, recorded when a declaration is saved.
  """
  @spec bound(Backend.t() | nil) :: map() | nil
  def bound(nil), do: nil

  def bound(%Backend{} = backend) do
    endpoint =
      case Sources.service_facts(backend) do
        %{endpoint: %{value: origin}} -> origin
        _none -> nil
      end

    provider =
      case Backend.logical_provider(backend) do
        nil -> nil
        provider -> to_string(provider)
      end

    %{"provider" => provider, "endpoint" => endpoint}
  end

  @doc "Whether evidence dated `as_of` is more than twelve months before `at`."
  @spec stale?(Date.t() | nil, DateTime.t() | Date.t()) :: boolean()
  def stale?(nil, _at), do: false
  def stale?(as_of, %DateTime{} = at), do: stale?(as_of, DateTime.to_date(at))

  def stale?(%Date{} = as_of, %Date{} = at),
    do: Date.compare(as_of, Date.shift(at, year: -1)) == :lt

  @doc """
  Validates the `aibom.document` setting (`{:document, value}`) or the
  `aibom.suppliers` setting (`{:suppliers, value}`). Returns the value, or a
  sentence naming the field at fault.
  """
  @spec validate({:document | :suppliers, term()}) :: {:ok, map()} | {:error, String.t()}
  def validate({kind, value}) when kind in [:document, :suppliers] and is_map(value) do
    with :ok <- no_email(value),
         :ok <- shape(kind, value) do
      {:ok, value}
    end
  catch
    {:invalid, path, problem} -> {:error, "#{Enum.join(path, ".")} #{problem}"}
  end

  def validate({_kind, _value}), do: {:error, "must be an object"}

  defp no_email(value) do
    if Enum.any?(strings(value), &Regex.match?(@email, &1)),
      do: {:error, "holds an email address; declarations name organizations, never a person"},
      else: :ok
  end

  defp strings(value) when is_binary(value), do: [value]
  defp strings(value) when is_list(value), do: Enum.flat_map(value, &strings/1)

  defp strings(value) when is_map(value),
    do: Enum.flat_map(value, fn {k, v} -> strings(k) ++ strings(v) end)

  defp strings(_value), do: []

  ## Shapes

  defp shape(:document, doc) do
    object(doc, [], ~w(organization subject default_tlp applications), fn
      "organization", v, path -> organization(v, path)
      "subject", v, path -> subject(v, path)
      "default_tlp", v, path -> enum(v, @tlp, path)
      "applications", v, path -> keyed(v, path, @name, &application/2)
    end)
  end

  defp shape(:suppliers, suppliers), do: keyed(suppliers, [], @short, &supplier/2)

  defp organization(v, path) do
    object(v, path, ~w(name url), fn
      "name", v, path -> text(v, @name, path)
      "url", v, path -> url(v, path)
    end)

    required(v, "name", path)
  end

  defp subject(v, path) do
    object(v, path, ~w(name version intended_use description), fn
      "name", v, path -> text(v, @name, path)
      "version", v, path -> text(v, @short, path)
      key, v, path when key in ["intended_use", "description"] -> text(v, @long, path)
    end)

    required(v, "name", path)
  end

  defp application(v, path) do
    object(v, path, ~w(supplier licence evidence), fn
      "supplier", v, path -> organization(v, path)
      "licence", v, path -> licence(v, path)
      "evidence", v, path -> evidence(v, path)
    end)

    one_of(v, ~w(supplier licence), path)
  end

  defp supplier(v, path) do
    object(
      v,
      path,
      ~w(region retention training_use classification supplier terms bound),
      fn
        "region", v, path -> region(v, path)
        "retention", v, path -> retention(v, path)
        "training_use", v, path -> training(v, path)
        "classification", v, path -> classification(v, path)
        "supplier", v, path -> supplier_org(v, path)
        "terms", v, path -> terms(v, path)
        "bound", v, path -> bound_shape(v, path)
      end
    )

    one_of(v, ~w(region retention training_use classification supplier terms), path)
  end

  defp region(v, path) do
    object(v, path, ~w(value evidence), fn
      "value", v, path -> matches(v, @region, "a region name such as eu-west-1", path)
      "evidence", v, path -> evidence(v, path)
    end)

    required(v, "value", path)
  end

  defp retention(v, path) do
    object(v, path, ~w(summary days evidence), fn
      "summary", v, path -> text(v, @summary, path)
      "days", v, path -> days(v, path)
      "evidence", v, path -> evidence(v, path)
    end)

    required(v, "summary", path)
  end

  defp training(v, path) do
    object(v, path, ~w(value note evidence), fn
      "value", v, path -> enum(v, @training, path)
      "note", v, path -> text(v, @summary, path)
      "evidence", v, path -> evidence(v, path)
    end)

    required(v, "value", path)
  end

  defp classification(v, path) do
    object(v, path, ~w(value evidence), fn
      "value", v, path -> text(v, 64, path)
      "evidence", v, path -> evidence(v, path)
    end)

    required(v, "value", path)
  end

  defp supplier_org(v, path) do
    object(v, path, ~w(name url evidence), fn
      "name", v, path -> text(v, @name, path)
      "url", v, path -> url(v, path)
      "evidence", v, path -> evidence(v, path)
    end)

    required(v, "name", path)
  end

  defp terms(v, path) do
    object(v, path, ~w(name url evidence models), fn
      "name", v, path -> text(v, @name, path)
      "url", v, path -> url(v, path)
      "evidence", v, path -> evidence(v, path)
      "models", v, path -> keyed(v, path, @name, &licence/2)
    end)

    required(v, "name", path)
  end

  defp licence(v, path) do
    object(v, path, ~w(name url evidence), fn
      "name", v, path -> text(v, @name, path)
      "url", v, path -> url(v, path)
      "evidence", v, path -> evidence(v, path)
    end)

    required(v, "name", path)
  end

  defp bound_shape(v, path) do
    object(v, path, ~w(provider endpoint), fn
      _key, nil, _path -> :ok
      "provider", v, path -> text(v, 64, path)
      "endpoint", v, path -> text(v, 256, path)
    end)
  end

  defp evidence(v, path) do
    object(v, path, ~w(ref as_of), fn
      "ref", v, path -> reference(v, path)
      "as_of", v, path -> as_of(v, path)
    end)

    one_of(v, ~w(ref as_of), path)
  end

  ## Values

  defp object(v, path, allowed, check) when is_map(v) do
    case Map.keys(v) -- allowed do
      [] -> Enum.each(v, fn {key, value} -> check.(key, value, path ++ [key]) end)
      [extra | _] -> invalid(path ++ [extra], "is not a field this declaration has")
    end
  end

  defp object(_v, path, _allowed, _check), do: invalid(path, "must be an object")

  defp keyed(v, path, limit, check) when is_map(v) do
    if map_size(v) > @max_entries, do: invalid(path, "holds more than #{@max_entries} entries")

    Enum.each(v, fn {key, value} ->
      text(key, limit, path ++ [inspect(key)])
      check.(value, path ++ [key])
    end)
  end

  defp keyed(_v, path, _limit, _check), do: invalid(path, "must be an object")

  defp required(v, key, path) do
    if Map.has_key?(v, key), do: :ok, else: invalid(path ++ [key], "is required")
  end

  defp one_of(v, keys, path) do
    if Enum.any?(keys, &Map.has_key?(v, &1)),
      do: :ok,
      else: invalid(path, "needs at least one of: " <> Enum.join(keys, ", "))
  end

  defp text(v, limit, path) when is_binary(v) do
    cond do
      not String.valid?(v) ->
        invalid(path, "must be text")

      String.trim(v) == "" ->
        invalid(path, "must not be blank")

      byte_size(v) > limit ->
        invalid(path, "must be at most #{limit} bytes")

      String.match?(v, ~r/[\x00-\x08\x0B-\x1F\x7F]/) ->
        invalid(path, "must not hold control characters")

      true ->
        :ok
    end
  end

  defp text(_v, _limit, path), do: invalid(path, "must be text")

  defp enum(v, allowed, path) do
    if v in allowed, do: :ok, else: invalid(path, "must be one of " <> Enum.join(allowed, ", "))
  end

  defp matches(v, pattern, words, path) when is_binary(v) do
    if Regex.match?(pattern, v), do: :ok, else: invalid(path, "must be #{words}")
  end

  defp matches(_v, _pattern, words, path), do: invalid(path, "must be #{words}")

  defp days(v, _path) when is_integer(v) and v >= 0 and v <= @max_days, do: :ok
  defp days(_v, path), do: invalid(path, "must be a whole number of days up to #{@max_days}")

  defp url(v, path) do
    text(v, @ref, path)

    if https?(v),
      do: :ok,
      else:
        invalid(
          path,
          "must be an https URL with no user information and no credential in its query"
        )
  end

  defp reference(v, path) do
    text(v, @ref, path)

    cond do
      https?(v) -> :ok
      not String.contains?(v, "://") and Regex.match?(@document_id, v) -> :ok
      true -> invalid(path, "must be an https URL or a document id")
    end
  end

  defp https?(v) do
    case URI.parse(v) do
      %URI{scheme: "https", host: host, userinfo: nil, query: query}
      when is_binary(host) and host != "" ->
        not credential_query?(query)

      _other ->
        false
    end
  end

  defp credential_query?(nil), do: false

  defp credential_query?(query) do
    query
    |> URI.query_decoder()
    |> Enum.any?(fn {name, _value} -> Regex.match?(@credential_param, name) end)
  rescue
    _malformed -> true
  end

  defp as_of(v, path) when is_binary(v) do
    case Date.from_iso8601(v) do
      {:ok, date} ->
        if Date.compare(date, Date.utc_today()) == :gt,
          do: invalid(path, "must not be in the future"),
          else: :ok

      {:error, _reason} ->
        invalid(path, "must be a date such as 2026-11-30")
    end
  end

  defp as_of(_v, path), do: invalid(path, "must be a date such as 2026-11-30")

  defp invalid(path, problem), do: throw({:invalid, path, problem})
end
