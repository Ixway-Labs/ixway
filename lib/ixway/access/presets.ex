defmodule Ixway.Access.Presets do
  @moduledoc """
  Role presets (ADR-0214 decision 5): named bundles over the stored role, the
  user-level disclosure bits, the unit-scope flag and the shape of a project
  grant. A preset is never stored; `detect/2` reads it back from the account.

  `resolve/1` is pure data. `apply/3` is the one audited command that writes a
  resolved preset to an account through the access module's locked account update,
  so every refusal of that command applies: a security administrator cannot
  assign owner or security_admin, cannot touch their own account, and cannot
  hand on a disclosure bit they do not hold; finance never holds prompt
  content. `apply/3` writes the account only. The project grant a preset
  describes (`:grant`) is placed per project by `Ixway.Access.put_grant/4`.

  Disclosure bits are stored on the account only for roles that read across
  projects (owner, operator, finance, leader, security_admin). For the project
  roles the bits belong to the grant, so a preset carries them there.
  """
  import Kernel, except: [apply: 3]

  alias Ixway.Access
  alias Ixway.Accounts.User

  @disclosures ~w(people_read content_read export_aggregate export_content)a
  @none Map.new(@disclosures, &{&1, false})

  @type name ::
          :member
          | :builder
          | :project_lead
          | :analyst
          | :finance
          | :leader
          | :platform_operator
          | :security_admin
          | :owner
  @type settings :: %{
          name: name(),
          label: String.t(),
          role: String.t(),
          self_content: boolean(),
          unit_scoped: boolean(),
          user_bits: %{atom() => boolean()},
          grant: nil | %{role: String.t(), bits: %{atom() => boolean()}}
        }

  # Order is display order. Bits follow each role's disclosure default (ADR-0214):
  # "metadata" resolves to people_read, "content" is never a default, and
  # a security administrator starts with none.
  @presets [
    member: %{
      label: "Member",
      role: "member",
      self_content: false,
      user_bits: @none,
      grant: %{role: "member", bits: @none}
    },
    builder: %{
      label: "Builder",
      role: "member",
      self_content: true,
      user_bits: @none,
      grant: %{role: "member", bits: @none}
    },
    project_lead: %{
      label: "Project lead",
      role: "project_admin",
      self_content: false,
      user_bits: @none,
      grant: %{role: "project_admin", bits: %{@none | people_read: true}}
    },
    analyst: %{
      label: "Analyst",
      role: "analyst",
      self_content: false,
      user_bits: @none,
      grant: %{role: "analyst", bits: %{@none | export_aggregate: true}}
    },
    finance: %{
      label: "Finance",
      role: "finance",
      self_content: false,
      user_bits: %{@none | export_aggregate: true},
      grant: nil
    },
    leader: %{
      label: "Leader",
      role: "leader",
      self_content: false,
      user_bits: %{@none | people_read: true, export_aggregate: true},
      grant: nil
    },
    platform_operator: %{
      label: "Platform operator",
      role: "operator",
      self_content: false,
      user_bits: %{@none | people_read: true},
      grant: nil
    },
    security_admin: %{
      label: "Security admin",
      role: "security_admin",
      self_content: false,
      user_bits: @none,
      grant: nil
    },
    owner: %{
      label: "Owner",
      role: "owner",
      self_content: false,
      user_bits: @none,
      grant: nil
    }
  ]
  @names Keyword.keys(@presets)
  @by_string Map.new(@names, &{Atom.to_string(&1), &1})

  @doc "Preset names in display order."
  @spec names() :: [name()]
  def names, do: @names

  @doc """
  A preset as concrete settings. Takes a name (atom or its string form) or
  `{name, unit_scoped: true}` for a unit-scoped analyst, finance or leader.
  """
  @spec resolve(preset :: name() | String.t() | {name() | String.t(), keyword()}) ::
          {:ok, settings()} | {:error, :unknown_preset | :unit_scope_unsupported}
  def resolve({name, opts}) when is_list(opts) do
    with {:ok, settings} <- resolve(name) do
      case Keyword.get(opts, :unit_scoped, false) do
        true when settings.role in ~w(analyst finance leader) ->
          {:ok, %{settings | unit_scoped: true}}

        true ->
          {:error, :unit_scope_unsupported}

        _ ->
          {:ok, settings}
      end
    end
  end

  def resolve(name) when is_binary(name), do: resolve(Map.get(@by_string, name))

  def resolve(name) when name in @names do
    {:ok, @presets |> Keyword.fetch!(name) |> Map.merge(%{name: name, unit_scoped: false})}
  end

  def resolve(_), do: {:error, :unknown_preset}

  @doc """
  The preset an account currently matches, or `:custom`. Compares the stored
  role, self content, the user-level bits, the unit-scope flag (only a scope
  choice for analyst, finance and leader) and every project grant. An owner
  who adjusts any resolved bit therefore reads as `:custom`. For an owner the
  bits are "as granted" and are not compared.
  """
  @spec detect(user :: struct(), grants :: [struct()]) :: name() | :custom
  def detect(%User{} = user, grants \\ []) do
    Enum.find(@names, :custom, fn name ->
      {:ok, settings} = resolve(name)
      matches?(settings, user, grants)
    end)
  end

  defp matches?(settings, user, grants) do
    user.role == settings.role and grants_match?(settings.grant, grants) and
      (settings.role == "owner" or
         (user.self_content == settings.self_content and
            unit_scope_matches?(settings, user) and bits(user) == settings.user_bits))
  end

  defp unit_scope_matches?(%{role: role}, _user) when role in ~w(analyst finance leader), do: true
  defp unit_scope_matches?(_settings, user), do: not user.unit_scoped

  defp grants_match?(nil, grants), do: grants == []

  defp grants_match?(%{role: role, bits: bits}, grants),
    do: Enum.all?(grants, &(&1.role == role and bits(&1) == bits))

  defp bits(record), do: Map.new(@disclosures, &{&1, Map.get(record, &1) == true})

  @doc """
  Applies a preset to an account as one audited command. Returns the updated
  account. Fails `{:error, :stale_version}` if the account changed since the
  supplied struct was read, and `{:error, :forbidden}` for anything the actor
  may not grant.
  """
  @spec apply(
          scope :: Ixway.Accounts.Scope.t() | nil,
          user :: struct(),
          preset :: name() | String.t() | {name() | String.t(), keyword()}
        ) :: {:ok, struct()} | {:error, term()}
  def apply(scope, %User{id: id, access_version: version}, preset) do
    with {:ok, settings} <- resolve(preset) do
      attrs =
        Map.merge(settings.user_bits, %{
          role: settings.role,
          self_content: settings.self_content,
          unit_scoped: settings.unit_scoped
        })

      Access.change(scope, fn -> write(scope, id, version, settings, attrs) end)
    end
  end

  defp write(scope, id, version, settings, attrs) do
    with {:ok, updated} <- Access.update_user_locked(scope, id, attrs, version) do
      Access.audit!(scope, :preset_apply, id, updated.access_version, %{
        user_id: id,
        preset: Atom.to_string(settings.name)
      })

      {:ok, updated}
    end
  end
end
