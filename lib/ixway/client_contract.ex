defmodule Ixway.ClientContract do
  @moduledoc """
  The versioned, language-neutral contract embedded in every ixway release.

  The JSON sources live beside the SDKs so non-Elixir clients can consume the
  exact same files. They are embedded at compile time because an OTP release
  does not otherwise carry the repository's `sdk/` tree.
  """

  @version "1"
  @client_path Path.expand("../../sdk/conformance/client_contract.json", __DIR__)
  @streaming_path Path.expand("../../sdk/conformance/streaming_contract.json", __DIR__)
  @economics_path Path.expand("../../sdk/conformance/economics_contract.json", __DIR__)
  @external_resource @economics_path
  @economics_json File.read!(@economics_path)
  @external_resource @client_path
  @external_resource @streaming_path
  @client_json File.read!(@client_path)
  @streaming_json File.read!(@streaming_path)

  @doc "Returns the wire contract version used in conformance URLs."
  @spec version() :: String.t()
  def version, do: @version

  @doc "Returns the exact client contract bytes embedded in this release."
  @spec client_json() :: binary()
  def client_json, do: @client_json

  @doc "Returns the embedded streaming contract bytes, including event examples."
  @spec streaming_json() :: binary()
  def streaming_json, do: @streaming_json

  @doc "Decodes the embedded client contract for local inspection."
  @spec client() :: map()
  def client, do: Jason.decode!(@client_json)

  @doc "Decodes the embedded streaming contract for local inspection."
  @spec streaming() :: map()
  def streaming, do: Jason.decode!(@streaming_json)

  @doc "Returns the embedded economics contract bytes used by quote and receipt clients."
  @spec economics_json() :: binary()
  def economics_json, do: @economics_json

  @doc "Lists each versioned contract URL with the SHA-256 digest of the bytes served."
  @spec manifest() :: map()
  def manifest do
    %{
      "schema_version" => "1.0",
      "contract_version" => @version,
      "files" => [
        contract_file("client-contract", "client-contract.json", @client_json),
        contract_file("streaming-contract", "streaming-contract.json", @streaming_json),
        contract_file("economics-contract", "economics-contract.json", @economics_json)
      ]
    }
  end

  defp contract_file(id, name, contents) do
    %{
      "id" => id,
      "url" => "/conformance/v#{@version}/#{name}",
      "sha256" => :crypto.hash(:sha256, contents) |> Base.encode16(case: :lower)
    }
  end
end
