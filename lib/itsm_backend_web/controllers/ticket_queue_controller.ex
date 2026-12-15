defmodule ItsmBackendWeb.TicketQueueController do
  @moduledoc """
  The owner's ticket Auto-work panel (owner direction, 15 December 2026): the queue's switches (on/off, pause,
  automatic completion, attempts, done status), its entries, and adding, retrying, cancelling or completing one.

  The AI owns the queue (`services/ticket_queue.py`). The account always comes from the authenticated session,
  never from the browser; the AI answers only for the machine owner (`ticket_queue_owner_only` otherwise).
  Changes need CSRF for cookie sessions, cross to the AI with only their own checked fields and are sent once:
  an uncertain outcome is never retried here. Only the AI's named refusals reach the browser, with the AI's own
  fixed sentence; anything else is `ticket_queue_unavailable`, never provider text.
  """
  use ItsmBackendWeb, :controller
  use ItsmBackendWeb.RequestContract

  require Logger

  alias ItsmBackend.RuntimeConfig
  alias ItsmBackendWeb.AuthRequest

  request_contract(:status, [])

  request_contract(:config,
    optional_body: ~w(enabled auto_complete paused max_attempts retry_delay_seconds done_status)
  )

  request_contract(:enqueue,
    required_body: ["ticket_key"],
    optional_body: ~w(request plan summary max_attempts)
  )

  request_contract(:retry, required_body: ["entry_id"])
  request_contract(:cancel, required_body: ["entry_id"])
  request_contract(:complete, required_body: ["entry_id"])

  @ticket_key ~r/\A[A-Z][A-Z0-9_]{0,9}-[1-9][0-9]{0,8}\z/
  @entry_id ~r/\A[a-f0-9]{12}\z/
  @done_status ~r/\A[A-Za-z][A-Za-z0-9 _-]{0,59}\z/
  @switches ~w(enabled auto_complete paused)
  @limits %{"request" => 600, "plan" => 240, "summary" => 300}

  # Refusals the AI names with a fixed code and sentence (services/ticket_queue.py, api/ticket_queue.py).
  @refusals ~w(ticket_queue_owner_only ticket_queue_unavailable ticket_already_queued ticket_key_invalid
               entry_not_found entry_running entry_completed entry_not_completed entry_not_retryable
               entry_invalid request_required max_attempts_invalid retry_delay_invalid done_status_invalid
               work_plan_needs_owner ticket_not_found tickets_not_configured tickets_read_failed
               ticket_transition_unavailable ticket_completion_failed ticket_completion_outcome_unknown)

  def status(conn, _params) do
    with {:ok, conn, ctx} <- AuthRequest.require_authenticated(conn) do
      ai_client = RuntimeConfig.ai_client!()

      if function_exported?(ai_client, :ticket_queue_status, 1) do
        respond(conn, ai_client.ticket_queue_status(ctx.user["user_id"]))
      else
        unavailable(conn)
      end
    else
      {:error, conn} -> conn
    end
  rescue
    error ->
      Logger.error("ticket queue status failed: #{Exception.message(error)}")
      unavailable(conn)
  end

  def config(conn, params) do
    case config_body(params) do
      {:ok, body} when map_size(body) > 0 -> command(conn, "config", body)
      _ -> invalid(conn)
    end
  end

  def enqueue(conn, params) do
    with key when is_binary(key) <- params["ticket_key"],
         true <- Regex.match?(@ticket_key, key),
         {:ok, texts} <- texts(params),
         {:ok, attempts} <- attempts(params) do
      command(conn, "enqueue", Map.merge(%{"ticket_key" => key}, Map.merge(texts, attempts)))
    else
      _ -> invalid(conn)
    end
  end

  def retry(conn, params), do: entry_command(conn, params, "retry")
  def cancel(conn, params), do: entry_command(conn, params, "cancel")
  def complete(conn, params), do: entry_command(conn, params, "complete")

  defp entry_command(conn, params, command) do
    entry_id = params["entry_id"]

    if is_binary(entry_id) and Regex.match?(@entry_id, entry_id) do
      command(conn, command, %{"entry_id" => entry_id})
    else
      invalid(conn)
    end
  end

  defp config_body(params) do
    switches =
      for key <- @switches, Map.has_key?(params, key), into: %{} do
        {key, params[key]}
      end

    with true <- Enum.all?(switches, fn {_key, value} -> is_boolean(value) end),
         {:ok, attempts} <- attempts(params),
         {:ok, delay} <- delay(params),
         {:ok, done} <- done_status(params) do
      {:ok, switches |> Map.merge(attempts) |> Map.merge(delay) |> Map.merge(done)}
    else
      _ -> :error
    end
  end

  defp attempts(%{"max_attempts" => value}) when is_integer(value) and value in 1..5,
    do: {:ok, %{"max_attempts" => value}}

  defp attempts(%{"max_attempts" => _}), do: :error
  defp attempts(_params), do: {:ok, %{}}

  defp delay(%{"retry_delay_seconds" => value}) when is_integer(value) and value in 5..3600,
    do: {:ok, %{"retry_delay_seconds" => value}}

  defp delay(%{"retry_delay_seconds" => _}), do: :error
  defp delay(_params), do: {:ok, %{}}

  defp done_status(%{"done_status" => value}) when is_binary(value) do
    if Regex.match?(@done_status, value), do: {:ok, %{"done_status" => value}}, else: :error
  end

  defp done_status(%{"done_status" => _}), do: :error
  defp done_status(_params), do: {:ok, %{}}

  defp texts(params) do
    Enum.reduce_while(@limits, {:ok, %{}}, fn {key, limit}, {:ok, acc} ->
      case Map.fetch(params, key) do
        :error -> {:cont, {:ok, acc}}
        {:ok, value} when is_binary(value) -> text_field(acc, key, value, limit)
        {:ok, _value} -> {:halt, :error}
      end
    end)
  end

  defp text_field(acc, key, value, limit) do
    if String.length(value) <= limit,
      do: {:cont, {:ok, Map.put(acc, key, value)}},
      else: {:halt, :error}
  end

  defp command(conn, command, body) do
    with {:ok, conn, ctx} <- AuthRequest.require_authenticated(conn, csrf: true) do
      ai_client = RuntimeConfig.ai_client!()

      if function_exported?(ai_client, :ticket_queue_command, 3) do
        respond(conn, ai_client.ticket_queue_command(ctx.user["user_id"], command, body))
      else
        unavailable(conn)
      end
    else
      {:error, conn} -> conn
    end
  rescue
    error ->
      Logger.error("ticket queue #{command} failed: #{Exception.message(error)}")
      unavailable(conn)
  end

  defp respond(conn, {:ok, body}) when is_map(body), do: json(conn, body)

  defp respond(conn, {:error, {:ai_service_error, status, %{"error" => code} = body}})
       when status in 400..499 and code in @refusals do
    message = if is_binary(body["message"]), do: String.slice(body["message"], 0, 300), else: nil
    payload = if message, do: %{error: code, message: message}, else: %{error: code}
    conn |> put_status(status) |> json(payload)
  end

  defp respond(conn, _error), do: unavailable(conn)

  defp invalid(conn) do
    conn |> put_status(:unprocessable_entity) |> json(%{error: "invalid_ticket_queue_request"})
  end

  defp unavailable(conn) do
    conn |> put_status(:service_unavailable) |> json(%{error: "ticket_queue_unavailable"})
  end
end
