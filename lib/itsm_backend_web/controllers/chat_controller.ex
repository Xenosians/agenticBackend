defmodule ItsmBackendWeb.ChatController do
  use ItsmBackendWeb, :controller

  use ItsmBackendWeb.RequestContract

  request_contract(:create,
    optional_body: ["title"]
  )

  request_contract(:index, optional_query: ["limit", "cursor", "q"])
  request_contract(:show, [])
  request_contract(:update, optional_body: ["title", "pinned"])

  request_contract(:search,
    required_query: ["q"]
  )

  request_contract(:history,
    optional_query: ["limit"]
  )

  alias ItsmBackend.Chats
  alias ItsmBackendWeb.AuthRequest

  request_contract(:delete, [])

  def create(conn, params) do
    case AuthRequest.require_authenticated(conn, csrf: true) do
      {:ok, conn, ctx} ->
        case Chats.create(ctx.user, params) do
          {:ok, chat} ->
            conn |> put_status(:created) |> json(%{chat: chat})

          {:error, _} ->
            conn |> put_status(:internal_server_error) |> json(%{error: "chat_create_failed"})
        end

      {:error, conn} ->
        conn
    end
  end

  # With any of limit, cursor or q the list is read a page at a time (the
  # sidebar's history); without them it is the whole list, as before.
  def index(conn, params) do
    case AuthRequest.require_authenticated(conn) do
      {:ok, conn, ctx} ->
        if Enum.any?(["limit", "cursor", "q"], &Map.has_key?(params, &1)),
          do: index_page(conn, ctx, params),
          else: index_all(conn, ctx)

      {:error, conn} ->
        conn
    end
  end

  defp index_all(conn, ctx) do
    case Chats.list(ctx.user) do
      {:ok, chats} ->
        json(conn, %{chats: chats})

      {:error, _} ->
        conn |> put_status(:internal_server_error) |> json(%{error: "chat_lookup_failed"})
    end
  end

  defp index_page(conn, ctx, params) do
    case Chats.page(ctx.user, params) do
      {:ok, page} ->
        json(conn, page)

      {:error, :invalid_chat_page} ->
        conn |> put_status(:bad_request) |> json(%{error: "invalid_chat_page"})

      {:error, _} ->
        conn |> put_status(:internal_server_error) |> json(%{error: "chat_lookup_failed"})
    end
  end

  def search(conn, params) do
    case AuthRequest.require_authenticated(conn) do
      {:ok, conn, ctx} ->
        case Chats.search(ctx.user, Map.get(params, "q")) do
          {:ok, results} ->
            json(conn, %{results: results})

          {:error, reason} when reason in [:search_query_required, :search_query_too_long] ->
            conn |> put_status(:bad_request) |> json(%{error: Atom.to_string(reason)})

          {:error, _} ->
            conn |> put_status(:internal_server_error) |> json(%{error: "chat_search_failed"})
        end

      {:error, conn} ->
        conn
    end
  end

  def show(conn, %{"id" => chat_id}) do
    case AuthRequest.require_authenticated(conn) do
      {:ok, conn, ctx} ->
        case Chats.get_authorized(ctx.user, chat_id) do
          {:ok, chat} ->
            json(conn, %{chat: chat})

          {:error, :not_found} ->
            conn |> put_status(:not_found) |> json(%{error: "chat_not_found"})

          {:error, :forbidden} ->
            conn |> put_status(:forbidden) |> json(%{error: "forbidden"})

          {:error, _} ->
            conn |> put_status(:internal_server_error) |> json(%{error: "chat_lookup_failed"})
        end

      {:error, conn} ->
        conn
    end
  end

  def update(conn, %{"id" => chat_id}) do
    case AuthRequest.require_authenticated(conn, csrf: true) do
      {:ok, conn, ctx} ->
        case Chats.update(ctx.user, chat_id, conn.body_params) do
          {:ok, chat} ->
            json(conn, %{chat: chat})

          {:error, :invalid_chat_update} ->
            conn |> put_status(:unprocessable_entity) |> json(%{error: "invalid_chat_update"})

          {:error, :not_found} ->
            conn |> put_status(:not_found) |> json(%{error: "chat_not_found"})

          {:error, :forbidden} ->
            conn |> put_status(:forbidden) |> json(%{error: "forbidden"})

          {:error, _} ->
            conn
            |> put_status(:service_unavailable)
            |> json(%{error: "chat_update_outcome_unknown"})
        end

      {:error, conn} ->
        conn
    end
  end

  def delete(conn, %{"id" => chat_id}) do
    case AuthRequest.require_authenticated(conn, csrf: true) do
      {:ok, conn, ctx} ->
        case Chats.archive(ctx.user, chat_id) do
          {:ok, _chat} ->
            json(conn, %{
              chat_id: chat_id,
              deleted: true
            })

          {:error, :not_found} ->
            conn
            |> put_status(:not_found)
            |> json(%{error: "chat_not_found"})

          {:error, :forbidden} ->
            conn
            |> put_status(:forbidden)
            |> json(%{error: "forbidden"})

          {:error, :chat_has_running_job} ->
            # Deleting would orphan a queued, running or approval-pending turn.
            conn
            |> put_status(:conflict)
            |> json(%{error: "chat_has_running_job"})

          {:error, _} ->
            conn
            |> put_status(:internal_server_error)
            |> json(%{error: "chat_delete_failed"})
        end

      {:error, conn} ->
        conn
    end
  end

  def history(conn, %{"id" => chat_id} = params) do
    case AuthRequest.require_authenticated(conn) do
      {:ok, conn, ctx} ->
        limit = parse_limit(Map.get(params, "limit"))

        version = if Enum.at(conn.path_info, 1) == "v2", do: 2, else: 1

        case Chats.history(ctx.user, chat_id, limit, version) do
          {:ok, messages} ->
            json(conn, %{chat_id: chat_id, messages: messages})

          {:error, :not_found} ->
            conn |> put_status(:not_found) |> json(%{error: "chat_not_found"})

          {:error, :forbidden} ->
            conn |> put_status(:forbidden) |> json(%{error: "forbidden"})

          {:error, _} ->
            conn |> put_status(:internal_server_error) |> json(%{error: "chat_history_failed"})
        end

      {:error, conn} ->
        conn
    end
  end

  defp parse_limit(nil), do: 100

  defp parse_limit(value) when is_binary(value) do
    case Integer.parse(value) do
      {n, ""} when n > 0 -> min(n, 200)
      _ -> 100
    end
  end

  defp parse_limit(value) when is_integer(value) and value > 0, do: min(value, 200)
  defp parse_limit(_), do: 100
end
