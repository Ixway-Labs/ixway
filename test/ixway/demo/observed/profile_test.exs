defmodule Ixway.Demo.Observed.ProfileTest do
  use Ixway.DataCase, async: false

  alias Ixway.Demo.Observed.Profile
  alias Ixway.Execution.Project
  alias Ixway.Gateway.{Backend, KeyCache, Keys}
  alias Ixway.Org

  test "refuses reconfiguration of the running app or a database outside its namespace" do
    config = Application.fetch_env!(:ixway, Repo)
    assert_raise ArgumentError, ~r/fresh ixway_observed_/, fn -> Profile.configure("shared") end

    assert_raise ArgumentError, ~r/before boot/, fn ->
      Profile.configure("ixway_observed_trial")
    end

    assert Application.fetch_env!(:ixway, Repo) == config
  end

  test "the rehearsal binds both models to a single credential-free loopback origin" do
    assert_raise ArgumentError, ~r/loopback/, fn ->
      Profile.topology("https://example.invalid")
    end

    url = "http://127.0.0.1:9131"
    config = Profile.topology(url)
    assert [source] = config[:backends]
    backend = Backend.from_config!(source)
    assert backend.base_url == url
    assert Backend.resolve_auth(backend) == {:headers, []}
    assert Enum.map(config[:declared_capabilities], & &1.model) == backend.models
    assert Enum.all?(config[:declared_capabilities], &(&1.backend == backend.id))
  end

  test "each rehearsal employee gets a distinct person, verified account and expiring personal key" do
    actors = Profile.actors()
    ids = Enum.map(actors, fn {_, actor} -> actor.key_id end)
    on_exit(fn -> Enum.each(ids, &KeyCache.invalidate_key/1) end)

    assert Enum.sort(Map.keys(actors)) == ~w(e07 e09 e12 e17 e19)

    for field <- [:key_id, :person_id, :user_id] do
      assert length(Enum.uniq_by(Map.values(actors), &Map.fetch!(&1, field))) == 5
    end

    for {name, actor} <- actors do
      principal = Org.principal_for_user(actor.user_id)
      assert principal.id == actor.person_id
      assert {:ok, key} = Keys.authenticate(actor.token)
      assert key.name == "observed:" <> name
      assert key.owner_user_id == actor.user_id
      assert key.project_id == Project.default_id()
      assert key.id == actor.key_id
      assert DateTime.diff(key.expires_at, DateTime.utc_now()) in 1..7200
    end
  end
end
