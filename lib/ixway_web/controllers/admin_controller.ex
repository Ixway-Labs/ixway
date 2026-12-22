defmodule IxwayWeb.AdminController do
  @moduledoc "Authenticated administration of keys, projects, pricing, settings and operations."

  use IxwayWeb, :controller

  alias IxwayWeb.CheckedCommand
  alias IxwayWeb.Plugs.AdminAuth

  @spec action(conn :: Plug.Conn.t(), opts :: keyword()) :: Plug.Conn.t()
  def action(conn, _opts) do
    CheckedCommand.run_http(
      conn,
      &AdminAuth.permitted_route?(conn, &1),
      fn staged ->
        # Every change-log row the call records reads "admin_api".
        Ixway.Changes.with_source("admin_api", fn ->
          apply(__MODULE__, action_name(conn), [staged, conn.params])
        end)
      end
    )
  end

  alias Ixway.Admin
  alias Ixway.Operator.{Operations, Settings}
  alias IxwayWeb.ErrorEnvelope

  @doc "Lists visible gateway keys without exposing bearer tokens."
  @spec keys(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def keys(conn, _params),
    do: json(conn, %{data: Enum.map(Admin.list_keys(conn.assigns.current_scope), &key_json/1)})

  @doc "Issues a gateway key and returns its token at creation."
  @spec create_key(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def create_key(conn, params) do
    case Admin.create_key(conn.assigns.current_scope, params) do
      {:ok, key, token} ->
        conn |> put_status(:created) |> json(%{data: key_json(key), token: token})

      {:error, changeset} ->
        validation_error(conn, changeset)
    end
  end

  @doc "Provisions the project credentials and configuration for a harness."
  @spec create_harness_bundle(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def create_harness_bundle(conn, params) do
    case Admin.create_harness_bundle(conn.assigns.current_scope, params) do
      {:ok, bundle} ->
        conn
        |> put_status(:created)
        |> json(%{
          data: %{
            name: bundle.name,
            project_id: bundle.project.id,
            dialect: bundle.dialect,
            model: bundle.model,
            model_key: key_json(bundle.model_key),
            telemetry_credential: telemetry_credential_json(bundle.telemetry_credential)
          },
          model_token: bundle.model_token,
          telemetry_token: bundle.telemetry_token,
          configuration: bundle.configuration
        })

      {:error, {:invalid, field, message}} ->
        ErrorEnvelope.invalid(conn, %{field => [message]})

      {:error, {_step, %Ecto.Changeset{} = changeset}} ->
        validation_error(conn, changeset)

      {:error, reason} ->
        validation_error(conn, reason)
    end
  end

  @doc "Lists the execution projects visible to this administrator."
  @spec projects(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def projects(conn, _params),
    do:
      json(conn, %{
        data:
          Enum.map(
            Ixway.Execution.list_projects(conn.assigns.current_scope, :project_configure),
            &project_json/1
          )
      })

  @doc "Creates an execution project under the caller's current authority."
  @spec create_project(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def create_project(conn, params) do
    case Admin.create_project(conn.assigns.current_scope, params) do
      {:ok, project} -> conn |> put_status(:created) |> json(%{data: project_json(project)})
      {:error, changeset} -> validation_error(conn, changeset)
    end
  end

  @doc "Changes the selected project's configuration at the expected revision."
  @spec update_project(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def update_project(conn, %{"project_id" => project_id} = params) do
    case Admin.update_project(
           conn.assigns.current_scope,
           project_id,
           Map.delete(params, "project_id")
         ) do
      {:ok, project} -> json(conn, %{data: project_json(project)})
      {:error, :not_found} -> not_found(conn, "No project with id #{project_id}.")
      {:error, changeset} -> validation_error(conn, changeset)
    end
  end

  @doc "Issues a project-scoped credential for telemetry ingestion."
  @spec create_telemetry_credential(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def create_telemetry_credential(conn, %{"project_id" => project_id} = params) do
    attrs = Map.drop(params, ["project_id"])

    case Admin.create_telemetry_credential(conn.assigns.current_scope, project_id, attrs) do
      {:ok, credential, token} ->
        conn
        |> put_status(:created)
        |> json(%{
          data: %{id: credential.id, name: credential.name, scopes: credential.scopes},
          token: token
        })

      {:error, changeset} ->
        validation_error(conn, changeset)
    end
  end

  @doc "Lists a project's telemetry credentials without returning their tokens."
  @spec telemetry_credentials(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def telemetry_credentials(conn, %{"project_id" => project_id}) do
    credentials =
      Enum.map(
        Admin.list_telemetry_credentials(conn.assigns.current_scope, project_id),
        &telemetry_credential_json/1
      )

    json(conn, %{data: credentials})
  end

  @doc "Revokes the named telemetry credential within its project."
  @spec revoke_telemetry_credential(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def revoke_telemetry_credential(conn, %{
        "project_id" => project_id,
        "credential_id" => credential_id
      }) do
    case Admin.revoke_telemetry_credential(conn.assigns.current_scope, project_id, credential_id) do
      {:ok, credential} ->
        json(conn, %{data: telemetry_credential_json(credential)})

      {:error, :not_found} ->
        not_found(
          conn,
          "No telemetry credential #{credential_id} belongs to project #{project_id}."
        )

      {:error, changeset} ->
        validation_error(conn, changeset)
    end
  end

  @doc "Changes the policy of the selected gateway key."
  @spec update_key(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def update_key(conn, %{"name" => name} = params) do
    case Admin.update_key(
           conn.assigns.current_scope,
           name,
           Map.delete(params, "name") |> Map.put_new("expected_version", params["revision"])
         ) do
      {:ok, key} -> json(conn, %{data: key_json(key)})
      {:error, :not_found} -> not_found(conn, "No key named #{name}.")
      {:error, changeset} -> validation_error(conn, changeset)
    end
  end

  @doc "Revokes the named key under the current administrator's authority."
  @spec revoke_key(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def revoke_key(conn, %{"name" => name}) do
    case Admin.revoke_key(conn.assigns.current_scope, name) do
      {:ok, key} -> json(conn, %{data: key_json(key)})
      {:error, :not_found} -> not_found(conn, "No such key.")
      {:error, reason} -> validation_error(conn, reason)
    end
  end

  @doc "Records an operator-supplied price for request accounting."
  @spec create_price(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def create_price(conn, params) do
    attrs = Map.put_new(params, "effective_from", DateTime.utc_now(:second))

    case Admin.declare_price(attrs) do
      {:ok, row} ->
        conn |> put_status(:created) |> json(%{data: %{id: row.id}})

      {:error, :managed_pricing} ->
        ErrorEnvelope.reply(
          conn,
          :managed_pricing,
          "Prices on this hosted deployment change only through an approved pricing " <>
            "proposal, so they cannot be declared here."
        )

      {:error, changeset} ->
        validation_error(conn, changeset)
    end
  end

  @doc "Registers a receiver for configured threshold crossings."
  @spec create_webhook(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def create_webhook(conn, params) do
    case Admin.create_webhook(params) do
      {:ok, endpoint} -> conn |> put_status(:created) |> json(%{data: %{id: endpoint.id}})
      {:error, changeset} -> validation_error(conn, changeset)
    end
  end

  @doc "Lists operator settings and their effective values."
  @spec settings(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def settings(conn, _params), do: json(conn, %{data: Admin.list_settings()})

  @doc "Validates and applies the requested setting change."
  @spec update_setting(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def update_setting(conn, %{"key" => key, "value" => value} = params) do
    case Settings.put_checked(
           conn.assigns.current_scope,
           key,
           value,
           params["revision"],
           "admin_api"
         ) do
      {:ok, setting} -> json(conn, %{data: setting})
      {:error, reason} -> setting_refused(conn, key, reason)
    end
  end

  @doc "Removes the stored override for a setting."
  @spec reset_setting(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def reset_setting(conn, %{"key" => key} = params) do
    case Settings.reset_checked(
           conn.assigns.current_scope,
           key,
           params["revision"],
           "admin_api"
         ) do
      {:ok, setting} -> json(conn, %{data: setting})
      {:error, reason} -> setting_refused(conn, key, reason)
    end
  end

  @doc "Lists stored secret metadata without returning credential values."
  @spec secrets(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def secrets(conn, _params),
    do: json(conn, %{data: Enum.map(Admin.list_secrets(), &secret_json/1)})

  @doc "Stores a named credential for use by authorized integrations."
  @spec create_secret(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def create_secret(conn, params) do
    case Admin.put_secret(conn.assigns.current_scope, params, "admin_api") do
      {:ok, secret} -> conn |> put_status(:created) |> json(%{data: secret_json(secret)})
      {:error, changeset} -> validation_error(conn, changeset)
    end
  end

  @doc "Deletes the named secret when no active reference blocks removal."
  @spec delete_secret(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def delete_secret(conn, %{"name" => name}) do
    case Admin.delete_secret(conn.assigns.current_scope, name, "admin_api") do
      {:ok, secret} ->
        json(conn, %{data: secret_json(secret)})

      {:error, :not_found} ->
        not_found(conn, "No secret named #{name}.")

      {:error, :in_use} ->
        ErrorEnvelope.reply(
          conn,
          :in_use,
          "Secret #{name} is still referenced by a backend or a setting. Point them at " <>
            "another secret, then delete this one."
        )

      {:error, reason} ->
        validation_error(conn, reason)
    end
  end

  @doc "Lists recent operations and the definitions available on this instance."
  @spec operations(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def operations(conn, _params) do
    json(conn, %{
      data: Enum.map(Admin.list_operations(), &operation_json/1),
      definitions: Operations.definitions()
    })
  end

  @doc "Submits a supported operation with its parameters and required confirmations."
  @spec create_operation(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def create_operation(conn, %{"kind" => kind} = params) do
    operation_params = Map.get(params, "params", %{})

    case Admin.request_operation(conn.assigns.current_scope, kind, operation_params, "admin_api") do
      {:ok, operation} ->
        conn |> put_status(:accepted) |> json(%{data: operation_json(operation)})

      {:error, :unknown_operation} ->
        ErrorEnvelope.reply(
          conn,
          :unknown_operation,
          "There is no operation called #{kind}. GET /api/admin/operations lists the ones " <>
            "this instance can run."
        )

      {:error, :confirmation_required} ->
        ErrorEnvelope.reply(
          conn,
          :confirmation_required,
          "This operation changes data or spends money, so it needs confirming. Send " <>
            "\"confirmation\": \"#{kind}\" in params."
        )

      {:error, %Ecto.Changeset{} = changeset} ->
        validation_error(conn, changeset)

      {:error, :invalid_params} ->
        ErrorEnvelope.reply(
          conn,
          :invalid_params,
          "The params do not fit this operation. GET /api/admin/operations describes the " <>
            "params each one takes."
        )

      {:error, :managed_operation} ->
        ErrorEnvelope.reply(
          conn,
          :managed_operation,
          "This maintenance operation is managed by the deployment operator."
        )

      {:error, reason} ->
        ErrorEnvelope.reply(
          conn,
          ErrorEnvelope.known_type(reason, :invalid_request),
          "The operation could not be queued. Check its params and send it again."
        )
    end
  end

  @doc "Requests cancellation of the selected operation."
  @spec cancel_operation(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def cancel_operation(conn, %{"operation_id" => operation_id} = params) do
    result =
      if params["confirm_worker_stopped"] in [true, "true"],
        do: Admin.confirm_worker_stopped(conn.assigns.current_scope, operation_id),
        else: Admin.cancel_operation(conn.assigns.current_scope, operation_id)

    case result do
      {:ok, operation} ->
        json(conn, %{data: operation_json(operation)})

      {:error, :not_cancellable} ->
        ErrorEnvelope.reply(
          conn,
          :not_cancellable,
          "Cancellation requires a queued operation. Worker-loss reconciliation requires " <>
            "a running operation with a terminal or absent job."
        )

      {:error, _} ->
        ErrorEnvelope.reply(conn, :forbidden, "This operation is outside your current authority.")
    end
  end

  defp key_json(key) do
    %{
      id: key.id,
      project_id: key.project_id,
      name: key.name,
      status: key.status,
      budget_usd: key.budget_usd,
      budget_window: key.budget_window,
      rpm_limit: key.rpm_limit,
      tpm_limit: key.tpm_limit,
      raw_capture: key.raw_capture,
      default_intent: key.default_intent,
      allowed_intents: key.allowed_intents,
      role: key.role,
      custody_kind: key.custody_kind,
      owner_user_id: key.owner_user_id,
      service_custodian_user_id: key.service_custodian_user_id,
      application_id: key.application_id,
      issued_by_user_id: key.issued_by_user_id,
      expires_at: key.expires_at,
      revision: key.credential_version
    }
  end

  defp project_json(project) do
    %{
      id: project.id,
      slug: project.slug,
      name: project.name,
      status: project.status,
      revision: project.revision,
      content_tier: project.content_tier,
      content_days: project.content_days,
      credential_max_days: project.credential_max_days,
      credential_rpm_limit: project.credential_rpm_limit,
      credential_tpm_limit: project.credential_tpm_limit,
      credential_budget_usd: project.credential_budget_usd,
      credential_budget_window: project.credential_budget_window,
      credential_allowed_intents: project.credential_allowed_intents,
      max_batch_bytes: project.max_batch_bytes,
      max_spans_per_batch: project.max_spans_per_batch,
      max_attribute_bytes: project.max_attribute_bytes,
      spans_per_second: project.spans_per_second,
      detail_sample_rate: project.detail_sample_rate,
      content_sample_rate: project.content_sample_rate,
      tail_keep_errors: project.tail_keep_errors,
      tail_keep_slow_ms: project.tail_keep_slow_ms
    }
  end

  defp telemetry_credential_json(credential) do
    %{
      id: credential.id,
      project_id: credential.project_id,
      name: credential.name,
      status: credential.status,
      scopes: credential.scopes,
      inserted_at: credential.inserted_at
    }
  end

  defp secret_json(secret) do
    %{
      name: secret.name,
      purpose: secret.purpose,
      configured: true,
      updated_at: secret.updated_at
    }
  end

  defp operation_json(operation) do
    %{
      id: operation.id,
      kind: operation.kind,
      status: operation.status,
      params: operation.params,
      result: operation.result,
      error_code: operation.error_code,
      started_at: operation.started_at,
      finished_at: operation.finished_at,
      inserted_at: operation.inserted_at
    }
  end

  defp validation_error(conn, %Ecto.Changeset{} = changeset),
    do: ErrorEnvelope.invalid(conn, changeset)

  defp validation_error(conn, {:credential_policy_exceeded, violations}),
    do:
      ErrorEnvelope.reply(
        conn,
        :credential_policy_exceeded,
        IxwayWeb.CredentialPolicy.message(violations),
        IxwayWeb.CredentialPolicy.details(violations)
      )

  defp validation_error(conn, reason),
    do:
      ErrorEnvelope.reply(
        conn,
        ErrorEnvelope.known_type(reason, :invalid_request),
        "The action could not be completed with the current permissions or state."
      )

  defp not_found(conn, message), do: ErrorEnvelope.reply(conn, :not_found, message)

  # A settings refusal is either an atom — which becomes the type, as the
  # bare string always was — or what a validator wrote about the value, which
  # becomes the message under `invalid_value`. The status is the type's own
  # (`IxwayWeb.ErrorEnvelope.status/1`): a setting that does not exist is a
  # 404, one the environment fixes a 409, a hosted deployment's managed
  # pricing a 403, and a value the setting does not accept a 422.
  defp setting_refused(conn, key, reason) when is_binary(reason) do
    ErrorEnvelope.reply(
      conn,
      :invalid_value,
      "That is not a value setting #{key} accepts: #{String.trim_trailing(reason, ".")}.",
      %{"key" => key}
    )
  end

  defp setting_refused(conn, key, reason),
    do:
      ErrorEnvelope.reply(
        conn,
        ErrorEnvelope.known_type(reason, :invalid_value),
        setting_message(reason, key),
        %{"key" => key}
      )

  defp setting_message(:unknown_setting, key),
    do: "There is no setting called #{key}. GET /api/admin/settings lists them."

  defp setting_message(:environment_locked, key),
    do:
      "Setting #{key} is fixed by the server's environment, which outranks a stored " <>
        "value. Change it where the server is deployed."

  defp setting_message(:managed_pricing, key),
    do:
      "Prices on this hosted deployment change only through an approved pricing proposal, " <>
        "so setting #{key} cannot be changed here."

  defp setting_message(:managed_setting, key),
    do: "Setting #{key} is managed by the deployment operator."

  defp setting_message(_invalid_value, key),
    do: "That is not a value setting #{key} accepts."
end
