defmodule Ixway.AIBOMWebFixture do
  @moduledoc """
  The tree corpus reshaped into a bill worth reading, for the bill of
  materials page and its export: every request dispatched on a configured
  hosted backend (half of them asked by alias, and those answered with a
  provider-reported dated id), one asserted application
  whose name is a spreadsheet formula, and a person on every row, which
  neither the page nor the file may ever name.

  The corpus already carries what makes the page's default view matter:
  ninety-odd tools its harness was offered and a handful it called.
  """

  import Ecto.Query

  alias Ixway.Gateway.{Backend, Registry}
  alias Ixway.Observe.RequestRecord
  alias Ixway.{Repo, TreeSnapshot}

  @person ["alice@example.com", "alice-account-uuid", "alice-laptop"]
  @formula ~s{=HYPERLINK("http://evil.example","x")}

  @doc "What a person on the corpus's rows is called: none of it may appear."
  def person, do: @person

  @doc "The application name that is a spreadsheet formula."
  def formula, do: @formula

  @doc """
  Restores the snapshot and shapes it. Registers the backend and restores
  the registry when the test exits; call from a test's own process.
  """
  def shape(snapshot) do
    original = Registry.snapshot()
    ExUnit.Callbacks.on_exit(fn -> Registry.restore(original) end)
    Enum.each(Registry.backends(), &Registry.delete_backend(&1.id))

    :ok =
      Registry.put_backend(%Backend{
        id: "anthropic",
        provider: :anthropic,
        base_url: "https://api.anthropic.com",
        auth: {:api_key, "sk-ant-test-secret"},
        models: ["claude-sonnet-5", "claude-opus-5"]
      })

    TreeSnapshot.restore(snapshot)

    ids = Repo.all(from r in RequestRecord, order_by: [r.requested_at, r.id], select: r.id)
    {sonnet, opus} = Enum.split(ids, div(length(ids), 2))

    set(ids,
      backend_id: "anthropic",
      asserted_user: "alice@example.com",
      account_uuid: "alice-account-uuid",
      device_id: "alice-laptop"
    )

    # Sonnet's provider reported a dated id on every request (ADR-0295);
    # opus's rows predate the record.
    set(sonnet,
      resolved_model: "claude-sonnet-5",
      requested_model: "sonnet",
      served_model: "claude-sonnet-5-20261001",
      served_source: "response"
    )

    set(opus,
      resolved_model: "claude-opus-5",
      requested_model: "claude-opus-5",
      served_model: nil,
      served_source: nil
    )

    set(Enum.take(opus, 2), application_name: @formula, release: "1.0.0")

    ids
  end

  defp set(ids, set),
    do: Repo.update_all(from(r in RequestRecord, where: r.id in ^ids), set: set)
end
