defmodule ItsmBackendWeb.WorkOverviewController do
  use ItsmBackendWeb, :controller

  use ItsmBackendWeb.RequestContract

  request_contract(:tickets, optional_query: ["status", "project"])
  request_contract(:assets, optional_query: ["text", "status", "owner_id", "asset_type"])

  alias ItsmBackend.RuntimeConfig
  alias ItsmBackendWeb.AuthRequest

  # Owner decisions 4 Dec 2026: the Tasks list (Jira tickets assigned to the
  # owner plus unassigned open ones in service-desk projects, filterable by
  # status and project) and the IT assets inventory (search, owner, status).
  # Read-only: the AI reads them for the signed-in account. Only the named
  # filters are forwarded, each bounded; the AI's fixed refusals pass through
  # and anything else becomes "unavailable".
  @ticket_filters %{"status" => 100, "project" => 20}
  @asset_filters %{"text" => 200, "status" => 100, "owner_id" => 100, "asset_type" => 100}
  @named_refusals %{
    "tickets" => ~w(tickets_not_configured tickets_filter_invalid tickets_read_failed),
    "assets" => ~w(assets_not_configured assets_filter_invalid assets_read_failed)
  }

  def tickets(conn, params),
    do: read(conn, params, "tickets", :tickets_overview, @ticket_filters)

  def assets(conn, params),
    do: read(conn, params, "assets", :assets_overview, @asset_filters)

  defp read(conn, params, kind, callback, allowed) do
    case AuthRequest.require_authenticated(conn) do
      {:ok, conn, ctx} ->
        case filters(params, allowed) do
          {:ok, filters} -> ask(conn, ctx, kind, callback, filters)
          :error -> conn |> put_status(:unprocessable_entity) |> json(%{error: "filter_invalid"})
        end

      {:error, conn} ->
        conn
    end
  rescue
    _error -> unavailable(conn, kind)
  end

  defp ask(conn, ctx, kind, callback, filters) do
    ai_client = RuntimeConfig.ai_client!()

    if function_exported?(ai_client, callback, 2) do
      case apply(ai_client, callback, [ctx.user["user_id"], filters]) do
        {:ok, body} when is_map(body) ->
          json(conn, body)

        {:error, {:ai_service_error, status, %{"error" => code} = body}} ->
          refusal(conn, kind, status, code, body)

        _error ->
          unavailable(conn, kind)
      end
    else
      unavailable(conn, kind)
    end
  end

  defp filters(params, allowed) do
    Enum.reduce_while(allowed, {:ok, %{}}, fn {name, maximum}, {:ok, acc} ->
      case Map.get(params, name) do
        nil ->
          {:cont, {:ok, acc}}

        "" ->
          {:cont, {:ok, acc}}

        value when is_binary(value) and byte_size(value) <= maximum ->
          {:cont, {:ok, Map.put(acc, name, value)}}

        _value ->
          {:halt, :error}
      end
    end)
  end

  defp refusal(conn, kind, status, code, body) do
    if code in Map.fetch!(@named_refusals, kind) do
      message = body["message"]

      payload =
        if is_binary(message),
          do: %{error: code, message: String.slice(message, 0, 300)},
          else: %{error: code}

      conn |> put_status(if(status == 422, do: 422, else: 503)) |> json(payload)
    else
      unavailable(conn, kind)
    end
  end

  defp unavailable(conn, kind) do
    conn
    |> put_status(:service_unavailable)
    |> json(%{error: "#{kind}_unavailable"})
  end
end
