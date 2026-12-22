defmodule Ixway.Admin.Operations.SettingGroup do
  @moduledoc """
  The shared mechanics of an operation that changes a coherent group of
  settings together, including secret and egress references that
  `Ixway.Admin.Operations.SettingChange` refuses: `mail.configure` and
  `labeling.configure`.

  Each change is a stored value (`nil` stores "not set"). The fence pins the
  edit revision (`Ixway.Operator.Settings.revision/1`) of every setting in
  the group, changed or not, because what the change does depends on the
  ones it leaves alone. The write is `Ixway.Operator.Settings.put_checked/5`
  with source `"mcp"` for each changed key, in one transaction.

  A secret reference must name a stored secret outside the host's
  `deployment.` namespace; the plan never carries a credential. On a managed
  installation a URL must pass `Ixway.EgressGuard`, at planning and again at
  apply.
  """

  alias Ixway.Admin.Operations.SettingChange
  alias Ixway.EgressGuard
  alias Ixway.Operator.{Refusal, Secret, SettingPresentation, Settings}
  alias Ixway.Repo

  @secret_name ~r/\A[a-z][a-z0-9_.-]{1,63}\z/
  # Shapes of provider credentials and ixway tokens. A secret reference is a
  # short lowercase name; a value like these is a key pasted in its place.
  @credential_prefixes ~w(sk- sk_ re_ xkeysib- sg. key- ixk_ ixt_ pk_ rk_ ghp_ xox)

  @typedoc "Setting key to the value the plan stores."
  @type changes :: %{optional(String.t()) => term()}

  @doc """
  Casts each harness field with `cast_field` (`field, value -> {:ok, value}`)
  into `%{"settings" => %{setting_key => value}}`, `fields` mapping each
  field to its setting key. Stops at the first refusal.
  """
  @spec cast_fields(
          args :: map(),
          fields :: %{String.t() => String.t()},
          cast_field :: (String.t(), term() -> {:ok, term()} | {:error, String.t()})
        ) :: {:ok, %{String.t() => changes()}} | {:error, String.t()}
  def cast_fields(args, fields, cast_field) do
    args
    |> Enum.sort()
    |> Enum.reduce_while(%{}, fn {field, value}, acc ->
      case cast_field.(field, value) do
        {:ok, cast} -> {:cont, Map.put(acc, Map.fetch!(fields, field), cast)}
        {:error, message} -> {:halt, {:error, message}}
      end
    end)
    |> case do
      {:error, message} -> {:error, message}
      settings -> {:ok, %{"settings" => settings}}
    end
  end

  @doc """
  A secret name for `field`, or nil to clear it. Refuses anything that looks
  like a credential, without repeating it.
  """
  @spec secret_name(field :: String.t(), value :: term()) ::
          {:ok, String.t() | nil} | {:error, String.t()}
  def secret_name(_field, nil), do: {:ok, nil}

  def secret_name(field, value) when is_binary(value) do
    cond do
      credential_like?(value) ->
        {:error,
         "#{field} names a stored secret and never carries a key. Store the key with " <>
           "request_credential_entry and name the secret it creates."}

      String.starts_with?(value, "deployment.") ->
        {:error, "#{field} cannot name a secret in the host's deployment namespace."}

      Regex.match?(@secret_name, value) ->
        {:ok, value}

      true ->
        {:error, "#{field} is a secret name: lowercase letters, digits, '.', '_' or '-'."}
    end
  end

  def secret_name(field, _value), do: {:error, "#{field} is a secret name, or null to clear it."}

  @doc "Whether `value` starts like a provider credential or an ixway token."
  @spec credential_prefix?(value :: String.t()) :: boolean()
  def credential_prefix?(value) when is_binary(value),
    do: String.starts_with?(String.downcase(value), @credential_prefixes)

  defp credential_like?(value) do
    credential_prefix?(value) or
      byte_size(value) > 64 or
      Regex.match?(~r/[A-Z]/, value) or
      Regex.match?(~r/\A[0-9a-f-]{32,}\z/, value)
  end

  @doc "An http(s) URL for `field` with a host and no credentials, query or fragment; nil clears it."
  @spec url(field :: String.t(), value :: term()) ::
          {:ok, String.t() | nil} | {:error, String.t()}
  def url(_field, nil), do: {:ok, nil}

  def url(field, value) when is_binary(value) do
    uri = URI.parse(value)

    cond do
      uri.scheme not in ["http", "https"] or uri.host in [nil, ""] ->
        {:error, "Give #{field} as an http(s) URL."}

      uri.userinfo != nil or uri.query != nil or uri.fragment != nil ->
        {:error, "#{field} never carries credentials, a query or a fragment."}

      true ->
        {:ok, value}
    end
  end

  def url(field, _value), do: {:error, "Give #{field} as an http(s) URL, or null to clear it."}

  @doc "`value` cast as setting `key` takes it, with the Configure pages' refusal words."
  @spec cast_value(field :: String.t(), key :: String.t(), value :: term()) ::
          {:ok, term()} | {:error, String.t()}
  def cast_value(field, key, value) do
    case Settings.cast(key, value) do
      {:ok, cast} ->
        {:ok, cast}

      {:error, {:expected_one_of, allowed}} ->
        {:error, "#{field}: choose one of #{Enum.join(allowed, ", ")}."}

      {:error, reason} ->
        {:error, "#{field}: #{Refusal.sentence(reason)}."}
    end
  end

  @doc "The host of a URL, or nil."
  @spec host(url :: term()) :: String.t() | nil
  def host(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{host: host} when is_binary(host) and host != "" -> host
      _ -> nil
    end
  end

  def host(_url), do: nil

  @doc "The value `key` will have once `changes` apply."
  @spec effective(changes :: changes(), key :: String.t()) :: term()
  def effective(changes, key) do
    case Map.fetch(changes, key) do
      {:ok, value} -> value
      :error -> Settings.value!(key)
    end
  end

  @doc """
  Why the installation refuses this group change now, as a sentence, or
  nil: a changed key is hidden, locked or environment-set; a secret
  reference names no stored secret; or, on a managed installation, a URL
  fails the egress check.
  """
  @spec refusal(changes :: changes(), secret_keys :: [String.t()], url_keys :: [String.t()]) ::
          String.t() | nil
  def refusal(changes, secret_keys, url_keys) do
    keys = changes |> Map.keys() |> Enum.sort()

    Enum.find_value(keys, &SettingChange.installation_refusal/1) ||
      Enum.find_value(keys, &missing_secret(&1, changes[&1], secret_keys)) ||
      Enum.find_value(keys, &egress_refusal(&1, changes[&1], url_keys))
  end

  defp missing_secret(key, name, secret_keys) when is_binary(name) do
    if key in secret_keys and Repo.get(Secret, name) == nil,
      do:
        "#{key} names #{name}, which is not a stored secret. Store the key with " <>
          "request_credential_entry first."
  end

  defp missing_secret(_key, _name, _secret_keys), do: nil

  defp egress_refusal(key, url, url_keys) when is_binary(url) do
    if key in url_keys, do: egress_check(key, url)
  end

  defp egress_refusal(_key, _url, _url_keys), do: nil

  @doc """
  On a managed installation, why `url` (the value of setting `key`) fails
  `Ixway.EgressGuard`, as a sentence; nil when it passes or the
  installation is self-run.
  """
  @spec egress_check(key :: String.t(), url :: String.t()) :: String.t() | nil
  def egress_check(key, url) do
    with true <- Ixway.ManagedPolicy.managed?(),
         {:error, reason} <- EgressGuard.check_url(url) do
      "#{key} is refused: #{reason}"
    else
      _passes -> nil
    end
  end

  @doc "Before and after text for the changed keys, as the review dialog says each."
  @spec rows(changes :: changes()) :: {String.t(), String.t()}
  def rows(changes) do
    changes
    |> Enum.sort()
    |> Enum.map(fn {key, value} ->
      setting = setting(key)

      {"#{setting.label}: #{SettingPresentation.before_text(setting)}",
       "#{setting.label}: #{SettingPresentation.after_text(setting, value)}"}
    end)
    |> Enum.unzip()
    |> then(fn {before, after_} -> {Enum.join(before, " · "), Enum.join(after_, " · ")} end)
  end

  @doc "Each changed key's review consequences, in key order."
  @spec setting_consequences(changes :: changes()) :: [String.t()]
  def setting_consequences(changes) do
    changes
    |> Enum.sort()
    |> Enum.flat_map(fn {key, value} ->
      SettingPresentation.review_consequences(setting(key), value)
    end)
  end

  @doc "The fence: every group key's edit revision."
  @spec fence(keys :: [String.t()]) :: %{String.t() => non_neg_integer()}
  def fence(keys), do: Map.new(keys, &{&1, Settings.revision(&1)})

  @doc """
  Writes `changes` with source `"mcp"` in one transaction, after checking
  that no key in `fence` moved. The person's assured scope is re-checked by
  each write.
  """
  @spec write(scope :: term(), changes :: changes(), fence :: map()) ::
          :ok | {:error, String.t()}
  def write(scope, changes, fence) when is_map(fence) do
    Repo.transact(fn ->
      with :ok <- unmoved(fence),
           :ok <- write_each(scope, changes, fence) do
        {:ok, :ok}
      end
    end)
    |> case do
      {:ok, :ok} -> :ok
      {:error, message} -> {:error, message}
    end
  end

  defp unmoved(fence) do
    case Enum.find(Enum.sort(fence), fn {key, revision} -> Settings.revision(key) != revision end) do
      nil -> :ok
      {key, _revision} -> {:error, stale(key)}
    end
  end

  defp write_each(scope, changes, fence) do
    changes
    |> Enum.sort()
    |> Enum.reduce_while(:ok, fn {key, value}, :ok ->
      case Settings.put_checked(scope, key, value, Map.get(fence, key), "mcp") do
        {:ok, _resolved} ->
          {:cont, :ok}

        {:error, :stale_revision} ->
          {:halt, {:error, stale(key)}}

        {:error, reason} ->
          {:halt, {:error, "#{key} was not changed: #{Refusal.sentence(reason)}."}}
      end
    end)
  end

  defp stale(key), do: "#{key} changed after this plan was made; propose the plan again."

  @doc "The setting's definition and current resolution, for presentation."
  @spec setting(key :: String.t()) :: map()
  def setting(key) do
    definition = Enum.find(Settings.definitions(), &(&1.key == key))
    {:ok, resolved} = Settings.resolve(key)
    Map.merge(definition, resolved)
  end
end
