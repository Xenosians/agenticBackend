defmodule ItsmBackendWeb.ChatPagesTest do
  @moduledoc """
  The sidebar's chat history (owner decision, 26 November 2026): the list is read
  a page at a time, newest first with pinned chats on top, and a title filter
  searches every chat on the server, not only the loaded ones. Pages are keyed by
  the last row's (pinned, updated_at, chat_id), so a chat that moves or appears
  between two reads is never shown twice or skipped silently.
  """
  use ItsmBackendWeb.ConnCase, async: false

  alias ItsmBackend.{Chats, Surreal}
  alias ItsmBackendWeb.AuthTestSupport

  setup do
    owner = AuthTestSupport.authenticated_identity!()
    other = AuthTestSupport.authenticated_identity!()
    marker = :crypto.strong_rand_bytes(4) |> Base.encode16(case: :lower)
    %{owner: owner, other: other, marker: marker}
  end

  test "a paged read walks every chat once, pinned first, newest first", %{owner: owner} do
    created = for index <- 1..7, do: chat_at!(owner, "Chat #{index}", index)
    pinned = Enum.at(created, 1)
    pin!(pinned)

    {pages, cursors} = walk(owner, limit: 3)

    ids = pages |> List.flatten() |> Enum.map(& &1["chat_id"])
    # The identity's own default chat plus the seven, each exactly once.
    assert length(ids) == 8
    assert ids == Enum.uniq(ids)
    assert hd(ids) == pinned["chat_id"]

    unpinned = Enum.drop(ids, 1)
    # The identity's own chat was created now, after the fixed dates above, so it is the newest.
    newest_first =
      created |> Enum.reject(&(&1 == pinned)) |> Enum.reverse() |> Enum.map(& &1["chat_id"])

    assert unpinned == [owner.chat["chat_id"] | newest_first]
    assert Enum.map(pages, &length/1) == [3, 3, 2]
    # Every page but the last names where the next one starts; the last names none.
    assert Enum.drop(cursors, -1) |> Enum.all?(&is_binary/1)
    assert List.last(cursors) == nil
  end

  test "a page is the requested size, at most 100, and 50 by default", %{owner: owner} do
    for index <- 1..3, do: chat_at!(owner, "Sized #{index}", index)

    assert %{"chats" => [_, _], "next_cursor" => cursor} = page!(owner, %{"limit" => "2"})
    assert is_binary(cursor)
    # Without a limit a page holds 50, so all four fit and there is no next page.
    assert %{"chats" => all, "next_cursor" => nil} = page!(owner, %{"q" => ""})
    assert length(all) == 4
    # Without any page parameter the whole list comes back as before (older clients).
    assert %{"chats" => listed} = page!(owner, %{})
    refute Map.has_key?(page!(owner, %{}), "next_cursor")
    assert length(listed) == 4

    for bad <- ["0", "-1", "101", "x", "2.5"] do
      assert conn_for(owner) |> get("/api/v1/chats", %{"limit" => bad}) |> json_response(400) ==
               %{"error" => "invalid_chat_page"}
    end
  end

  test "a chat touched between two reads is not shown twice", %{owner: owner} do
    created = for index <- 1..5, do: chat_at!(owner, "Moving #{index}", index)
    first = page!(owner, %{"limit" => "2"})
    seen = Enum.map(first["chats"], & &1["chat_id"])

    # The oldest chat gets a new turn and jumps to the top: the next page does not repeat what was read.
    {:ok, _} = Chats.touch(hd(created)["chat_id"])

    rest = walk_from(owner, first["next_cursor"], 2)
    rest_ids = Enum.map(rest, & &1["chat_id"])
    assert MapSet.disjoint?(MapSet.new(seen), MapSet.new(rest_ids))
    assert rest_ids == Enum.uniq(rest_ids)
  end

  test "a cursor is opaque, owner-bound and refused when forged", %{owner: owner, other: other} do
    for index <- 1..3, do: chat_at!(owner, "Cursor #{index}", index)
    %{"next_cursor" => cursor} = page!(owner, %{"limit" => "1"})

    for forged <- [
          "",
          "not-a-cursor",
          Base.url_encode64("{\"u\":\"x\"}", padding: false),
          cursor <> "x"
        ] do
      assert conn_for(owner) |> get("/api/v1/chats", %{"cursor" => forged}) |> json_response(400) ==
               %{"error" => "invalid_chat_page"}
    end

    # Another owner's session cannot continue this owner's list.
    assert conn_for(other) |> get("/api/v1/chats", %{"cursor" => cursor}) |> json_response(400) ==
             %{"error" => "invalid_chat_page"}
  end

  test "a title filter searches every chat on the server, page by page", %{
    owner: owner,
    other: other,
    marker: marker
  } do
    matching = for index <- 1..4, do: chat_at!(owner, "Printer #{marker} #{index}", index)
    _plain = for index <- 1..5, do: chat_at!(owner, "Unrelated #{index}", 10 + index)
    {:ok, _} = Chats.create(other.user, %{"title" => "Printer #{marker} foreign"})
    {:ok, archived} = Chats.create(owner.user, %{"title" => "Printer #{marker} archived"})
    {:ok, _} = Chats.archive(owner.user, archived["chat_id"])

    {pages, _} = walk(owner, limit: 3, q: "  PRINTER #{String.upcase(marker)} ")
    ids = pages |> List.flatten() |> Enum.map(& &1["chat_id"])

    assert ids == matching |> Enum.reverse() |> Enum.map(& &1["chat_id"])
    # Matched as literal text: a pattern character is not a wildcard.
    assert %{"chats" => [], "next_cursor" => nil} = page!(owner, %{"q" => "Printer%"})

    assert conn_for(owner)
           |> get("/api/v1/chats", %{"q" => String.duplicate("a", 201)})
           |> json_response(400) == %{"error" => "invalid_chat_page"}

    # A cursor belongs to its filter: it cannot continue the unfiltered list.
    %{"next_cursor" => filtered_cursor} = page!(owner, %{"limit" => "1", "q" => marker})

    assert conn_for(owner)
           |> get("/api/v1/chats", %{"cursor" => filtered_cursor})
           |> json_response(400) == %{"error" => "invalid_chat_page"}
  end

  test "every row keeps the list's shape, including whether it is working", %{owner: owner} do
    chat_at!(owner, "Shape", 1)
    %{"chats" => rows} = page!(owner, %{"limit" => "5"})

    for row <- rows do
      assert is_binary(row["chat_id"]) and is_binary(row["title"])
      assert is_boolean(row["pinned"]) and is_boolean(row["working"])
      assert is_binary(row["updated_at"])
    end
  end

  test "an unauthenticated read is refused", %{owner: _owner} do
    assert build_conn() |> get("/api/v1/chats", %{"limit" => "5"}) |> json_response(401)
  end

  test "a legacy chat without a pinned field is paged by its date among the unpinned", %{
    owner: owner
  } do
    older = chat_at!(owner, "Older", 1)
    legacy = chat_at!(owner, "Legacy", 2)
    newer = chat_at!(owner, "Newer", 3)

    {:ok, _} =
      Surreal.query("UPDATE type::record('chat', $id) UNSET pinned;", %{"id" => legacy["chat_id"]})

    {pages, _} = walk(owner, limit: 1)
    rows = List.flatten(pages)

    assert Enum.map(rows, & &1["chat_id"]) ==
             [owner.chat["chat_id"], newer["chat_id"], legacy["chat_id"], older["chat_id"]]

    assert Enum.find(rows, &(&1["chat_id"] == legacy["chat_id"]))["pinned"] == false
  end

  # A chat whose updated_at is `offset` seconds after a fixed base, so the order is exact.
  defp chat_at!(identity, title, offset) do
    {:ok, chat} = Chats.create(identity.user, %{"title" => title})

    at =
      ~U[2026-11-01 00:00:00.000000Z]
      |> DateTime.add(offset, :second)
      |> DateTime.to_iso8601()

    {:ok, _} =
      Surreal.query("UPDATE type::record('chat', $id) SET updated_at = $at;", %{
        "id" => chat["chat_id"],
        "at" => Surreal.datetime(at)
      })

    chat
  end

  defp pin!(chat) do
    {:ok, _} =
      Surreal.query("UPDATE type::record('chat', $id) SET pinned = true;", %{
        "id" => chat["chat_id"]
      })
  end

  defp page!(identity, params) do
    conn_for(identity) |> get("/api/v1/chats", params) |> json_response(200)
  end

  defp walk(identity, opts) do
    params =
      %{"limit" => Integer.to_string(Keyword.fetch!(opts, :limit))}
      |> then(&if opts[:q], do: Map.put(&1, "q", opts[:q]), else: &1)

    Stream.unfold({params, :start}, fn
      {_params, nil} ->
        nil

      {params, cursor} ->
        query = if cursor == :start, do: params, else: Map.put(params, "cursor", cursor)
        %{"chats" => chats, "next_cursor" => next} = page!(identity, query)
        {{chats, next}, {params, next}}
    end)
    |> Enum.to_list()
    |> Enum.unzip()
  end

  defp walk_from(identity, cursor, limit) do
    Stream.unfold(cursor, fn
      nil ->
        nil

      cursor ->
        %{"chats" => chats, "next_cursor" => next} =
          page!(identity, %{"limit" => Integer.to_string(limit), "cursor" => cursor})

        {chats, next}
    end)
    |> Enum.to_list()
    |> List.flatten()
  end

  defp conn_for(identity),
    do: build_conn() |> AuthTestSupport.bearer_conn(identity.auth.raw_token)
end
