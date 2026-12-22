defmodule Mix.Tasks.Ixway.Demo.Reset do
  @shortdoc "Reproduces an owned demo in a new database without deleting the source"
  @moduledoc """
  A non-destructive fresh-copy reset using the verified source clock and catalog.

      MIX_ENV=test mix ixway.demo.reset --source ixway_demo_old --database ixway_demo_new \\
        --credentials /tmp/demo-new-credentials.json --receipt /tmp/demo-new-reset.json

  The source must be stopped, owned and compatible with the current catalog.
  Destination databases and artifact files must not exist. Source rows and
  private credentials are preserved; no credentials are copied. A failed copy
  retains its new database and private staging directory for recovery.
  Gateway-rehearsal manifests are not supported by this fixture reset.
  """
  use Mix.Task
  alias Ixway.Demo.Reset
  alias Mix.Tasks.Ixway.Demo

  @doc false
  def options!(argv) do
    {opts, rest} =
      OptionParser.parse!(argv,
        strict: [source: :string, database: :string, credentials: :string, receipt: :string]
      )

    if rest != [] or is_nil(opts[:source]) or is_nil(opts[:database]),
      do: Mix.raise("Supply --source and an explicitly new --database")

    opts |> Keyword.put(:destination, opts[:database]) |> Keyword.delete(:database)
  end

  @impl Mix.Task
  def run(argv) do
    if Mix.env() != :test,
      do: Mix.raise("Use MIX_ENV=test to preserve a running development gateway")

    case Reset.run(options!(argv), &Demo.run_fresh/1) do
      {:ok, receipt} -> Mix.shell().info(Jason.encode!(receipt, pretty: true))
      {:error, reason} -> Mix.raise("Fresh-copy reset refused: #{inspect(reason)}")
    end
  end
end
