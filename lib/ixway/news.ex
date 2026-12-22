defmodule Ixway.News do
  @moduledoc """
  Product news stored and rendered by Tayori. Publication is a checked
  instance operation. The authority lock, entry and scheduled announcement
  job commit together; readers hear of the entry only after commit.

  Segments are audiences, with OR semantics. An empty audience is everyone.
  `user:<id>` targets one account; a trusted cloud extension may supply its
  own current reader segments. Billing delivery and acknowledgement remain
  the cloud application's responsibility, independent of news being seen.
  """
  import Ecto.Query
  alias Ixway.{Access, Commands, Repo}

  @doc "Published entries in this reader's inbox. Dismissals apply before the page limit."
  @spec inbox(reader :: Tayori.Reader.t(), limit :: pos_integer(), category :: String.t() | nil) ::
          [Tayori.Entry.t()]
  def inbox(reader, limit, category \\ nil) do
    config = Tayori.Config.get()

    reader
    |> inbox_query()
    |> Tayori.Query.in_category(config, category)
    |> order_by([e], desc_nulls_last: e.pinned_at, desc: e.published_at, desc: e.id)
    |> limit(^limit)
    |> Repo.all(prefix: config.prefix)
    |> Tayori.with_translations(config, reader)
  end

  @doc "Counts visible, undismissed entries since the reader's last visit."
  @spec unread(reader :: Tayori.Reader.t()) :: non_neg_integer()
  def unread(reader) do
    query = inbox_query(reader)
    since = Tayori.new_after(reader)
    query = if since, do: where(query, [e], e.published_at > ^since), else: query
    Repo.aggregate(query, :count, prefix: Tayori.Config.get().prefix)
  end

  @doc "Dismisses a currently visible entry for this reader, returning false if it is outside the inbox."
  @spec dismiss(reader :: Tayori.Reader.t(), id :: term()) :: :ok | :error | false
  def dismiss(reader, id) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         true <-
           Repo.exists?(where(inbox_query(reader), [e], e.id == ^uuid),
             prefix: Tayori.Config.get().prefix
           ) do
      Tayori.Announcements.dismiss(reader, uuid)
    end
  end

  defp inbox_query(reader) do
    hidden = from d in Tayori.Dismissal, where: d.reader == ^reader.id, select: d.entry_id

    Tayori.Config.get()
    |> Tayori.Query.visible(reader, DateTime.utc_now())
    |> where([e], e.id not in subquery(hidden))
  end

  @doc "Whether this caller can publish a notice in the current installation."
  @spec publishable?(caller :: Ixway.Accounts.Scope.t() | nil) :: boolean()
  def publishable?(caller),
    do: Commands.writable?() and Access.allowed?(caller, :operate_instance)

  defp authorize_publication(caller),
    do: if(publishable?(caller), do: :ok, else: {:error, :forbidden})

  defp changed(id), do: Commands.after_commit(fn -> Tayori.broadcast({Tayori, :changed, id}) end)

  @doc "Render the same validated entry the publisher will submit, without writing it."
  @spec preview(caller :: Ixway.Accounts.Scope.t() | nil, attrs :: map()) ::
          {:ok, Tayori.Entry.t()} | {:error, atom() | Ecto.Changeset.t()}
  def preview(caller, attrs) do
    with :ok <- authorize_publication(caller),
         {:ok, changeset} <- entry_changeset(attrs),
         {:ok, entry} <- Ecto.Changeset.apply_action(changeset, :insert) do
      {:ok, %{entry | translation: Tayori.Entry.translation(entry, "en", ["en"])}}
    end
  end

  @doc "Upcoming all-reader notices written by this publisher through the dashboard."
  @spec scheduled(caller :: Ixway.Accounts.Scope.t() | nil, limit :: pos_integer()) :: [
          Tayori.Entry.t()
        ]
  def scheduled(caller, limit) do
    scope = Access.current(caller)

    if Access.allowed?(scope, :operate_instance) do
      mine(scope)
      |> order_by([e], asc: e.published_at, asc: e.id)
      |> limit(^limit)
      |> Repo.all()
      |> Repo.preload(:translations)
    else
      []
    end
  end

  # Integration-owned and targeted publications have their own publisher.
  defp mine(scope) do
    author = %{"type" => "human", "id" => scope.actor_id}

    from e in Tayori.Entry,
      where: e.author == ^author and e.segments == [] and is_nil(e.announced_at),
      where: e.published_at > fragment("clock_timestamp() AT TIME ZONE 'UTC'")
  end

  @doc "Withdraw a future notice if the publisher still has authority and the schedule matches."
  @spec cancel(
          caller :: Ixway.Accounts.Scope.t() | nil,
          id :: Ecto.UUID.t(),
          expected_time :: String.t()
        ) :: {:ok, Ecto.UUID.t()} | {:error, :forbidden | :unavailable}
  def cancel(caller, id, expected_time),
    do: change_schedule(caller, id, expected_time, :cancel)

  @doc "Move a pending notice and its announcement job together under the current schedule."
  @spec reschedule(
          caller :: Ixway.Accounts.Scope.t() | nil,
          id :: Ecto.UUID.t(),
          expected_time :: String.t(),
          new_time :: String.t()
        ) :: {:ok, Ecto.UUID.t()} | {:error, :forbidden | :unavailable | :invalid_time}
  def reschedule(caller, id, expected_time, new_time) do
    case parse_timestamp(new_time) do
      {:ok, at, _} -> change_schedule(caller, id, expected_time, {:move, at})
      _ -> {:error, :invalid_time}
    end
  end

  defp change_schedule(caller, id, expected_time, action) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         {:ok, at, _offset} <- parse_timestamp(expected_time) do
      result =
        Repo.transact(fn -> change_schedule_locked(caller, id, at, action) end)

      if result == {:ok, id}, do: changed(id)
      result
    else
      _ -> {:error, :unavailable}
    end
  end

  defp change_schedule_locked(caller, id, at, action) do
    Access.lock!()
    scope = Access.current(caller)

    with :ok <- authorize_publication(scope) do
      mine(scope)
      |> where([e], e.id == ^id and e.published_at == ^at)
      |> write_schedule(action)
    end
  end

  defp parse_timestamp(time) when is_binary(time), do: DateTime.from_iso8601(time)
  defp parse_timestamp(_), do: {:error, :invalid_time}

  defp write_schedule(query, :cancel) do
    case Repo.delete_all(select(query, [e], e.id)) do
      {1, [id]} -> {:ok, id}
      _ -> {:error, :unavailable}
    end
  end

  defp write_schedule(query, {:move, at}) do
    query =
      from e in query,
        where: type(^at, :utc_datetime_usec) > fragment("clock_timestamp() AT TIME ZONE 'UTC'"),
        select: e

    case Repo.update_all(query, set: [published_at: at, updated_at: DateTime.utc_now()]) do
      {1, [entry]} ->
        :ok = Tayori.Jobs.entry_written(Tayori.Config.get(), entry)
        {:ok, entry.id}

      _ ->
        {:error, :unavailable}
    end
  end

  @doc "Publishes or schedules an authorized notice and announces the change after commit."
  @spec publish(caller :: term(), attrs :: map()) :: {:ok, Tayori.Entry.t()} | {:error, term()}
  def publish(caller, attrs) when is_map(attrs) do
    result =
      Repo.transaction(fn ->
        Access.lock!()
        scope = Access.current(caller)

        with :ok <- authorize_publication(scope),
             {:ok, changeset} <- entry_changeset(attrs),
             changeset =
               Ecto.Changeset.put_change(changeset, :author, %{
                 "type" => to_string(scope.actor_type),
                 "id" => scope.actor_id && to_string(scope.actor_id)
               }),
             {:ok, entry} <- Repo.insert(changeset) do
          :ok = Tayori.Jobs.entry_written(Tayori.Config.get(), entry)
          entry
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end)

    case result do
      {:ok, entry} ->
        changed(entry.id)
        {:ok, entry}

      error ->
        error
    end
  end

  defp entry_changeset(attrs) do
    with {:ok, content} <- content(attrs) do
      {:ok, Tayori.Entries.change(%Tayori.Entry{translations: []}, content)}
    end
  end

  defp content(%{"title" => title, "body" => body} = attrs)
       when is_binary(title) and is_binary(body) and byte_size(body) <= 100_000 do
    segments = Map.get(attrs, "segments", [])

    with true <- valid_segments?(segments),
         {:ok, at} <- publication_time(attrs["published_at"]) do
      {:ok,
       %{
         "slug" => attrs["slug"],
         "segments" => segments,
         "published_at" => at,
         "translations" => [
           %{
             "locale" => "en",
             "title" => title,
             "summary" => Map.get(attrs, "summary", ""),
             "body" => Kotoba.Content.from_markdown(body)
           }
         ]
       }}
    else
      _ -> {:error, :invalid_news}
    end
  end

  defp content(_), do: {:error, :invalid_news}

  defp valid_segments?(segments) when is_list(segments) and length(segments) <= 16,
    do:
      Enum.all?(
        segments,
        &(is_binary(&1) and byte_size(&1) <= 128 and String.match?(&1, ~r/\A[a-zA-Z0-9:_-]+\z/))
      )

  defp valid_segments?(_), do: false

  defp publication_time(at) when at in [nil, ""], do: {:ok, DateTime.utc_now()}
  defp publication_time(%DateTime{} = at), do: {:ok, at}

  defp publication_time(at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, parsed, _offset} -> {:ok, parsed}
      _ -> {:error, :invalid_time}
    end
  end

  defp publication_time(_), do: {:error, :invalid_time}
end
