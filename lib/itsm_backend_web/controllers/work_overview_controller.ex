defmodule ItsmBackendWeb.WorkOverviewController do
  use ItsmBackendWeb, :controller

  use ItsmBackendWeb.RequestContract

  request_contract(:tickets, optional_query: ["status", "project"])
  request_contract(:assets, optional_query: ["text", "status", "owner_id", "asset_type"])
  request_contract(:work_plan, [])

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
    "assets" => ~w(assets_not_configured assets_filter_invalid assets_read_failed),
    "work_plan" =>
      ~w(tickets_not_configured ticket_key_invalid ticket_not_found tickets_read_failed)
  }
  @ticket_key ~r/\A[A-Z][A-Z0-9_]{0,9}-[1-9][0-9]{0,8}\z/

  def tickets(conn, params),
    do: read(conn, params, "tickets", :tickets_overview, @ticket_filters)

  def assets(conn, params),
    do: read(conn, params, "assets", :assets_overview, @asset_filters)

  # Owner decision 4 Dec 2026: "Janus shows the plan and the exact request it
  # will run; a 'Do it' button sends that request (editable first), then the
  # usual approvals". The AI reads the ticket and its comments and drafts the
  # plan; nothing changes. Only a checked Jira key reaches the AI.
  def work_plan(conn, %{"key" => raw_key}) do
    case AuthRequest.require_authenticated(conn) do
      {:ok, conn, ctx} ->
        key = raw_key |> String.trim() |> String.upcase()

        if Regex.match?(@ticket_key, key) do
          ask_plan(conn, ctx, key)
        else
          conn |> put_status(:unprocessable_entity) |> json(%{error: "ticket_key_invalid"})
        end

      {:error, conn} ->
        conn
    end
  rescue
    _error -> unavailable(conn, "tickets")
  end

  defp ask_plan(conn, ctx, key) do
    ai_client = RuntimeConfig.ai_client!()

    if function_exported?(ai_client, :ticket_work_plan, 2) do
      case ai_client.ticket_work_plan(ctx.user["user_id"], key) do
        {:ok, body} when is_map(body) ->
          json(conn, body)

        {:error, {:ai_service_error, status, %{"error" => code} = body}} ->
          plan_refusal(conn, status, code, body)

        _error ->
          unavailable(conn, "tickets")
      end
    else
      unavailable(conn, "tickets")
    end
  end

  defp plan_refusal(conn, status, code, body) do
    if code in Map.fetch!(@named_refusals, "work_plan") do
      message = body["message"]

      payload =
        if code == "tickets_read_failed" and is_binary(message),
          do: %{error: code, message: String.slice(message, 0, 300)},
          else: %{error: code}

      status =
        case code do
          "ticket_not_found" -> 404
          "ticket_key_invalid" -> 422
          _code -> if status == 422, do: 422, else: 503
        end

      conn |> put_status(status) |> json(payload)
    else
      unavailable(conn, "tickets")
    end
  end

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
