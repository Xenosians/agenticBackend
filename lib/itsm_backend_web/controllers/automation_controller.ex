defmodule ItsmBackendWeb.AutomationController do
  @moduledoc """
  The owner's Automation board (SRS 2.0 FR-141, slice 1): what Janus did on
  its own (the durable ledger), what it runs next and the latest result of each
  kind of work, plus pause, resume and undo.

  The account always comes from the authenticated session, never from the
  browser. The AI answers only for the one account its owner automation
  belongs to; every other account is told `automation_owner_only`. Changes
  need CSRF for cookie sessions, cross to the AI with only their own checked
  fields and are sent once (an uncertain outcome is never retried here).
  """
  use ItsmBackendWeb, :controller
  use ItsmBackendWeb.RequestContract

  require Logger

  alias ItsmBackend.RuntimeConfig
  alias ItsmBackendWeb.AuthRequest

  request_contract(:board, [])
  request_contract(:pause, required_body: ["reason"])
  request_contract(:resume, [])
  request_contract(:undo, required_body: ["action_id"])

  @max_reason 300
  @action_id ~r/\A[a-f0-9]{1,64}\z/
  # Undo refusals the AI names with a fixed code; only these reach the browser.
  @undo_refusals ~w(not_found no_undo already_undone not_serving)

  def board(conn, _params) do
    with {:ok, conn, ctx} <- AuthRequest.require_authenticated(conn) do
      ai_client = RuntimeConfig.ai_client!()

      if function_exported?(ai_client, :automation_board, 1) do
        respond(conn, ai_client.automation_board(ctx.user["user_id"]))
      else
        unavailable(conn)
      end
    else
      {:error, conn} -> conn
    end
  rescue
    error ->
      Logger.error("automation board failed: #{Exception.message(error)}")
      unavailable(conn)
  end

  def pause(conn, params) do
    reason = params["reason"]

    if is_binary(reason) and String.trim(reason) != "" and String.length(reason) <= @max_reason do
      command(conn, "pause", %{"reason" => String.trim(reason)})
    else
      invalid(conn)
    end
  end

  def resume(conn, _params), do: command(conn, "resume", %{})

  def undo(conn, params) do
    action_id = params["action_id"]

    if is_binary(action_id) and Regex.match?(@action_id, action_id) do
      command(conn, "undo", %{"action_id" => action_id})
    else
      invalid(conn)
    end
  end

  defp command(conn, command, body) do
    with {:ok, conn, ctx} <- AuthRequest.require_authenticated(conn, csrf: true) do
      ai_client = RuntimeConfig.ai_client!()

      if function_exported?(ai_client, :automation_command, 3) do
        respond(conn, ai_client.automation_command(ctx.user["user_id"], command, body))
      else
        unavailable(conn)
      end
    else
      {:error, conn} -> conn
    end
  rescue
    error ->
      Logger.error("automation #{command} failed: #{Exception.message(error)}")
      unavailable(conn)
  end

  defp respond(conn, {:ok, body}) when is_map(body), do: json(conn, body)

  defp respond(conn, {:error, {:ai_service_error, 403, %{"detail" => "automation_owner_only"}}}) do
    conn |> put_status(:forbidden) |> json(%{error: "automation_owner_only"})
  end

  defp respond(conn, {:error, {:ai_service_error, status, %{"detail" => reason}}})
       when status in [404, 409] and reason in @undo_refusals do
    conn |> put_status(status) |> json(%{error: "automation_undo_refused", reason: reason})
  end

  defp respond(conn, _error), do: unavailable(conn)

  defp invalid(conn) do
    conn |> put_status(:unprocessable_entity) |> json(%{error: "invalid_automation_request"})
  end

  defp unavailable(conn) do
    conn |> put_status(:service_unavailable) |> json(%{error: "automation_unavailable"})
  end
end
