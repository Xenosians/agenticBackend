defmodule ItsmBackend.Chats.SurrealStore do
  @moduledoc false

  alias ItsmBackend.Surreal

  @table "chat"

  def create(chat) do
    statement = "CREATE ONLY type::record($table, $id) CONTENT $chat RETURN AFTER;"

    with {:ok, results} <-
           Surreal.query(statement, %{
             "table" => @table,
             "id" => chat["chat_id"],
             "chat" => Surreal.datetime_fields(chat, ~w(created_at updated_at archived_at))
           }),
         {:ok, record} <- single_or_nil(results) do
      {:ok, record}
    end
  end

  def get(chat_id) do
    statement = "SELECT * FROM ONLY type::record($table, $id);"

    with {:ok, chat_id} <- canonical_id(chat_id),
         {:ok, results} <- Surreal.query(statement, %{"table" => @table, "id" => chat_id}),
         {:ok, record} <- single_or_nil(results) do
      {:ok, record}
    end
  end

  def list_for_user(user_id) do
    statement = """
    SELECT * FROM chat
    WHERE user_id = $user_id AND archived_at = $archived_at
    ORDER BY pinned DESC, updated_at DESC;
    """

    with {:ok, results} <-
           Surreal.query(statement, %{"user_id" => user_id, "archived_at" => nil}),
         {:ok, rows} <- rows(results) do
      {:ok, rows || []}
    end
  end

  @doc """
  One page of the owner's active chats: pinned first, then newest first, ties
  broken by identity. `last_row` is the last row of the previous page
  (`{pinned, updated_at, chat_id}`), so rows that move between reads are neither
  repeated nor reordered. `needle` (lowercase) keeps only titles containing it
  as literal text. One row more than `limit` is read to tell whether a next page exists.

  Legacy rows have no `pinned` field, and SurrealDB sorts NONE after `false`, so
  the order uses `pinned = true` (`page_pinned`): a legacy row is ordered by its
  date among the unpinned ones, as the list shows it.
  """
  def page_for_user(user_id, limit, last_row, needle) do
    {cursor_clause, cursor_params} = page_after(last_row)
    filter = if needle, do: "AND string::contains(string::lowercase(title), $needle)", else: ""

    statement = """
    SELECT *, pinned = true AS page_pinned FROM chat
    WHERE user_id = $user_id AND archived_at = $archived_at #{filter} #{cursor_clause}
    ORDER BY page_pinned DESC, updated_at DESC, chat_id DESC
    LIMIT $limit;
    """

    params =
      %{"user_id" => user_id, "archived_at" => nil, "limit" => limit + 1}
      |> Map.merge(cursor_params)
      |> then(&if needle, do: Map.put(&1, "needle", needle), else: &1)

    with {:ok, results} <- Surreal.query(statement, params),
         {:ok, rows} <- rows(results) do
      {:ok, Enum.map(rows || [], &Map.delete(&1, "page_pinned"))}
    end
  end

  # A legacy row without `pinned` sorts with the unpinned ones (the list reads it as false).
  defp page_after(nil), do: {"", %{}}

  defp page_after({true, updated_at, chat_id}) do
    {"""
     AND (pinned != true
       OR updated_at < $after_updated
       OR (updated_at = $after_updated AND chat_id < $after_id))
     """, %{"after_updated" => Surreal.datetime(updated_at), "after_id" => chat_id}}
  end

  defp page_after({false, updated_at, chat_id}) do
    {"""
     AND pinned != true
     AND (updated_at < $after_updated
       OR (updated_at = $after_updated AND chat_id < $after_id))
     """, %{"after_updated" => Surreal.datetime(updated_at), "after_id" => chat_id}}
  end

  @doc """
  The owner's chats that have a turn still in progress: queued, running or
  waiting for the owner's approval.
  """
  def working_chat_ids(user_id) do
    statement = """
    SELECT VALUE conversation_id FROM job
    WHERE user_id = $user_id
      AND status INSIDE ["pending", "processing", "waiting_approval"]
      AND type::is_string(conversation_id);
    """

    with {:ok, results} <- Surreal.query(statement, %{"user_id" => user_id}),
         {:ok, ids} <- rows(results) do
      {:ok, MapSet.new(ids || [])}
    end
  end

  @doc """
  One owner's saved turns whose request text contains `needle`. The needle is
  a bound parameter compared case-insensitively as literal text.
  """
  def matching_turns(user_id, needle, limit) do
    statement = """
    SELECT conversation_id, message, created_at FROM job
    WHERE user_id = $user_id
      AND type::is_string(conversation_id)
      AND string::contains(string::lowercase(message), $needle)
    ORDER BY created_at DESC
    LIMIT $limit;
    """

    with {:ok, results} <-
           Surreal.query(statement, %{"user_id" => user_id, "needle" => needle, "limit" => limit}),
         {:ok, rows} <- rows(results) do
      {:ok, rows || []}
    end
  end

  def touch(chat_id, now) do
    statement = """
    UPDATE ONLY type::record($table, $id)
    SET updated_at = $now
    RETURN AFTER;
    """

    with {:ok, results} <-
           Surreal.query(statement, %{
             "table" => @table,
             "id" => chat_id,
             "now" => Surreal.datetime(now)
           }),
         {:ok, record} <- single_or_nil(results) do
      {:ok, record}
    end
  end

  def update(chat_id, user_id, changes, now) do
    changes =
      if Map.has_key?(changes, "title"),
        do: Map.put(changes, "title_source", "manual"),
        else: changes

    statement = """
    UPDATE ONLY type::record($table, $id)
    MERGE $changes
    WHERE user_id = $user_id AND archived_at = $archived_at
    RETURN AFTER;
    """

    with {:ok, results} <-
           Surreal.query(statement, %{
             "table" => @table,
             "id" => chat_id,
             "user_id" => user_id,
             "archived_at" => nil,
             "changes" => Map.put(changes, "updated_at", Surreal.datetime(now))
           }),
         {:ok, record} <- exact_record(results) do
      {:ok, record}
    end
  end

  # The query selects the first saved request rather than the latest arriving
  # callback. The compare-and-set cannot overwrite a concurrent manual rename.
  def title_from_first_request(chat_id, user_id) do
    statement = """
    BEGIN TRANSACTION;
    LET $first = (SELECT message, created_at FROM job
      WHERE conversation_id = $id AND user_id = $user_id
      ORDER BY created_at ASC LIMIT 1)[0];
    IF type::is_string($first.message) {
      UPDATE ONLY type::record($table, $id)
      SET title = string::slice(string::trim(string::replace($first.message, /\\s+/, " ")), 0, 160),
          title_source = "request"
      WHERE user_id = $user_id AND archived_at = $archived_at
        AND title = "New chat" AND (title_source = NONE OR title_source = "default");
    };
    COMMIT TRANSACTION;
    """

    case Surreal.query(statement, %{
           "table" => @table,
           "id" => chat_id,
           "user_id" => user_id,
           "archived_at" => nil
         }) do
      {:ok, _} -> :ok
      {:error, _} = error -> error
    end
  end

  def archive(chat_id, now) do
    statement = """
    UPDATE ONLY type::record($table, $id)
    SET archived_at = $now,
        updated_at = $now
    RETURN AFTER;
    """

    with {:ok, results} <-
           Surreal.query(
             statement,
             %{
               "table" => @table,
               "id" => chat_id,
               "now" => Surreal.datetime(now)
             }
           ),
         {:ok, record} <- single_or_nil(results) do
      {:ok, record}
    end
  end

  defp single_or_nil(results) do
    with {:ok, result} <- rows(results) do
      case result do
        nil -> {:ok, nil}
        [] -> {:ok, nil}
        [record | _] when is_map(record) -> {:ok, record}
        record when is_map(record) -> {:ok, record}
        other -> {:error, {:unexpected_chat_result, other}}
      end
    end
  end

  defp exact_record(results) do
    case rows(results) do
      {:ok, record} when is_map(record) -> {:ok, record}
      {:ok, [record]} when is_map(record) -> {:ok, record}
      _ -> {:error, :chat_update_outcome_unknown}
    end
  end

  defp rows([%{"status" => "OK", "result" => result} | _]), do: {:ok, result}
  defp rows(other), do: {:error, {:unexpected_surreal_response, other}}

  # The public API already accepts the storage-record alias. Resolve this one
  # documented identity shape explicitly instead of relying on RPC coercion.
  # Generated chat identities are 16 random bytes encoded as lowercase hex.
  defp canonical_id(@table <> ":" <> alias_id) do
    case Regex.run(~r/\A(?:([0-9a-f]{32})|⟨([0-9a-f]{32})⟩|`([0-9a-f]{32})`)\z/u, alias_id) do
      [_ | captures] -> {:ok, Enum.find(captures, &(&1 != ""))}
      _ -> {:error, :not_found}
    end
  end

  defp canonical_id(id) when is_binary(id), do: {:ok, id}
  defp canonical_id(_), do: {:error, :not_found}
end
