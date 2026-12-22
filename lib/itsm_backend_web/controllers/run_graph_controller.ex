defmodule ItsmBackendWeb.RunGraphController do
  use ItsmBackendWeb, :controller

  use ItsmBackendWeb.RequestContract

  request_contract(:graph, [])
  request_contract(:traces, optional_query: ["job_id", "limit"])

  alias ItsmBackend.RuntimeConfig
  alias ItsmBackendWeb.AuthRequest

  # Owner, 22 Dec 2026: the run graph shows why Janus took each step (selector,
  # router, specialist, guard, gateway, tool) with its tokens and timing. Read
  # only: the AI keeps one owner-only trace store per account; the owner here is
  # always the session's account, and only a checked job id and a bounded limit
  # are forwarded.
  @job_id ~r/\A[0-9a-f]{32}\z/

  def graph(conn, _params) do
    case AuthRequest.require_authenticated(conn) do
      {:ok, conn, _ctx} -> forward(conn, :run_graph, [])
      {:error, conn} -> conn
    end
  rescue
    _error -> unavailable(conn)
  end

  def traces(conn, params) do
    case AuthRequest.require_authenticated(conn) do
      {:ok, conn, ctx} ->
        case filters(params) do
          {:ok, filters} -> forward(conn, :run_graph_traces, [ctx.user["user_id"], filters])
          :error -> conn |> put_status(:unprocessable_entity) |> json(%{error: "filter_invalid"})
        end

      {:error, conn} ->
        conn
    end
  rescue
    _error -> unavailable(conn)
  end

  defp filters(params) do
    with {:ok, acc} <- job_filter(Map.get(params, "job_id"), %{}),
         {:ok, acc} <- limit_filter(Map.get(params, "limit"), acc) do
      {:ok, acc}
    end
  end

  defp job_filter(nil, acc), do: {:ok, acc}
  defp job_filter("", acc), do: {:ok, acc}

  defp job_filter(value, acc) when is_binary(value) do
    if Regex.match?(@job_id, value), do: {:ok, Map.put(acc, "job_id", value)}, else: :error
  end

  defp job_filter(_value, _acc), do: :error

  defp limit_filter(nil, acc), do: {:ok, acc}
  defp limit_filter("", acc), do: {:ok, acc}

  defp limit_filter(value, acc) when is_binary(value) do
    case Integer.parse(value) do
      {number, ""} when number in 1..200 ->
        {:ok, Map.put(acc, "limit", Integer.to_string(number))}

      _other ->
        :error
    end
  end

  defp limit_filter(_value, _acc), do: :error

  defp forward(conn, callback, args) do
    ai_client = RuntimeConfig.ai_client!()

    if function_exported?(ai_client, callback, length(args)) do
      case apply(ai_client, callback, args) do
        {:ok, body} when is_map(body) -> json(conn, body)
        _error -> unavailable(conn)
      end
    else
      unavailable(conn)
    end
  end

  defp unavailable(conn) do
    conn
    |> put_status(:service_unavailable)
    |> json(%{error: "run_graph_unavailable"})
  end
end
