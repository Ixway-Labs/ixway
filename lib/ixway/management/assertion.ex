defmodule Ixway.Management.Assertion do
  @moduledoc "Strict asymmetric service assertions, scoped to one installation, epoch and operation."
  alias Ixway.Management.Canonical

  @scopes ~w(capabilities:read operations:read directory:write authority:write usage:read usage:write runtime:read runtime:write)

  @doc "Lists the management permissions recognized in service assertions."
  @spec scopes() :: [String.t()]
  def scopes, do: @scopes

  @doc "Validates the deployment’s principal identities, signing keys and permitted scopes."
  @spec validate_trust(trust :: term()) :: {:ok, map()} | {:error, :invalid_trust}
  def validate_trust(%{"version" => 2, "principals" => principals} = trust)
      when map_size(trust) == 2 and is_list(principals) and length(principals) in 1..8 do
    with true <-
           Enum.all?(principals, fn p ->
             is_map(p) and map_size(p) == 4 and match?({:ok, _}, validate_trust(p))
           end),
         identities = Enum.map(principals, &{&1["issuer"], &1["subject"]}),
         true <- length(Enum.uniq(identities)) == length(identities),
         keys = Enum.flat_map(principals, & &1["keys"]),
         material = Enum.map(keys, &key_material/1),
         true <- length(Enum.uniq(material)) == length(material) do
      {:ok, trust}
    else
      _ -> {:error, :invalid_trust}
    end
  end

  def validate_trust(
        %{"issuer" => issuer, "subject" => subject, "keys" => keys, "scopes" => scopes} = trust
      )
      when map_size(trust) == 4 do
    if text?(issuer, 255) and text?(subject, 255) and valid_keys?(keys) and
         valid_scopes?(scopes, @scopes),
       do: {:ok, trust},
       else: {:error, :invalid_trust}
  end

  def validate_trust(_), do: {:error, :invalid_trust}

  # Base64 decoders accept alternate pad bits. Compare cryptographic points,
  # rather than the spelling of their validated coordinates, across signers.
  defp key_material(key),
    do:
      {Base.url_decode64!(key["x"], padding: false), Base.url_decode64!(key["y"], padding: false)}

  defp valid_keys?(keys) do
    is_list(keys) and length(keys) in 1..4 and Enum.all?(keys, &public_key?/1) and
      length(Enum.uniq_by(keys, & &1["kid"])) == length(keys)
  end

  defp valid_scopes?(scopes, allowed) do
    is_list(scopes) and scopes != [] and Enum.all?(scopes, &(&1 in allowed)) and
      length(scopes) == length(Enum.uniq(scopes))
  end

  @doc "Checks the signed assertion against the installation, requested permission and current time."
  @spec verify(token :: term(), identity :: map(), scope :: String.t(), now :: integer()) ::
          {:ok, map()} | {:error, :unauthenticated}
  def verify(token, identity, scope, now \\ System.system_time(:second))

  def verify(token, %{mode: "managed", trust: trust} = identity, scope, now)
      when is_binary(token) and byte_size(token) in 1..8192 and is_map(trust) do
    with %JOSE.JWS{fields: %{"kid" => kid, "typ" => "ixway-management+jwt"} = header} <-
           JOSE.JWT.peek_protected(token),
         true <- Map.keys(header) |> Enum.all?(&(&1 in ["kid", "typ"])),
         %JOSE.JWT{fields: unverified} <- JOSE.JWT.peek_payload(token),
         principal when is_map(principal) <- principal(trust, unverified),
         key when is_map(key) <- Enum.find(principal["keys"], &(&1["kid"] == kid)),
         {true, %JOSE.JWT{fields: claims}, _} <-
           JOSE.JWT.verify_strict(JOSE.JWK.from_map(key), ["ES256"], token),
         true <- valid_claims?(claims, identity, principal, scope, now) do
      {:ok, claims}
    else
      _ -> {:error, :unauthenticated}
    end
  rescue
    # Malformed JWS/JWK input is an untrusted protocol boundary, not a crash.
    _ -> {:error, :unauthenticated}
  catch
    _, _ -> {:error, :unauthenticated}
  end

  def verify(_, _, _, _), do: {:error, :unauthenticated}

  @doc "Receipt custody includes both issuer and subject for explicitly versioned trust."
  @spec principal_id(trust :: map(), claims :: map()) :: String.t()
  def principal_id(%{"version" => 2}, claims) do
    "v2:" <>
      Base.encode16(
        Canonical.digest([claims["iss"], claims["sub"]]),
        case: :lower
      )
  end

  def principal_id(_trust, claims), do: claims["sub"]

  defp principal(%{"version" => 2, "principals" => principals}, claims),
    do: Enum.find(principals, &(&1["issuer"] == claims["iss"] and &1["subject"] == claims["sub"]))

  defp principal(trust, _claims), do: trust

  defp valid_claims?(claims, identity, principal, scope, now) do
    identity_matches?(claims, identity, principal) and time_window?(claims, now) and
      text?(claims["jti"], 128) and valid_scopes?(claims["scope"], principal["scopes"]) and
      scope in claims["scope"]
  end

  defp identity_matches?(claims, identity, principal) do
    claims["iss"] == principal["issuer"] and claims["sub"] == principal["subject"] and
      claims["aud"] == "urn:ixway:installation:" <> identity.id and
      claims["epoch"] === identity.authority_epoch and
      claims["generation"] === identity.placement_generation
  end

  defp time_window?(claims, now) do
    iat = claims["iat"]
    exp = claims["exp"]
    nbf = claims["nbf"]

    Enum.all?([iat, exp, nbf], &is_integer/1) and
      iat <= now + 5 and iat >= now - 60 and nbf <= now and nbf >= iat - 5 and
      exp > now and exp > iat and exp <= iat + 60
  end

  defp public_key?(%{"kty" => "EC", "crv" => "P-256", "kid" => kid, "x" => x, "y" => y} = key) do
    text?(kid, 64) and coordinate?(x) and coordinate?(y) and
      Enum.all?(Map.keys(key), &(&1 in ~w(kty crv kid x y alg use key_ops))) and
      Map.get(key, "alg", "ES256") == "ES256" and Map.get(key, "use", "sig") == "sig" and
      Map.get(key, "key_ops", ["verify"]) == ["verify"]
  end

  defp public_key?(_), do: false

  defp coordinate?(value) when is_binary(value) do
    case Base.url_decode64(value, padding: false) do
      {:ok, bytes} -> byte_size(bytes) == 32
      _ -> false
    end
  end

  defp coordinate?(_), do: false
  defp text?(value, max), do: is_binary(value) and byte_size(value) in 1..max
end
