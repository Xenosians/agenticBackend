defmodule ItsmBackend.AIClient.Transport do
  @moduledoc """
  The one way Phoenix sends a request to the AI service.

  Every call gets a connection of its own, used once. The request says
  `connection: close`, so Mint closes the connection when the answer is in
  and Finch never puts it back. The AI requests' own pool
  (`ItsmBackend.AIFinch`, started in the application's supervision tree)
  also expires an idle connection at its next checkout
  (`conn_max_idle_time: 0`), so a connection whose answer the client gave
  up on (receive timeout: Mint does not close on it, and Finch checks the
  still-open connection back in) is never handed to the next request.

  Without this, the next AI call was written behind the late answer on that
  connection, so it read that answer as its own or waited for it (1 Dec
  2026: a Kali proposal reached the AI 21 minutes late, after Phoenix had
  already answered 503).

  The AI service is on the same host; one TCP handshake per call costs well
  under a millisecond.
  """

  @pool ItsmBackend.AIFinch
  @close {"connection", "close"}

  @doc "The pool every AI request uses."
  def child_spec(_options) do
    Finch.child_spec(name: @pool, pools: %{default: [conn_max_idle_time: 0, size: 50]})
  end

  @spec get(String.t(), keyword()) :: {:ok, Req.Response.t()} | {:error, Exception.t()}
  def get(url, options), do: request(:get, url, options)

  @spec post(String.t(), keyword()) :: {:ok, Req.Response.t()} | {:error, Exception.t()}
  def post(url, options), do: request(:post, url, options)

  defp request(method, url, options) do
    headers = Keyword.get(options, :headers, [])

    options
    |> Keyword.put(:method, method)
    |> Keyword.put(:url, url)
    |> Keyword.put(:headers, [@close | headers])
    |> Keyword.put(:finch, name: @pool)
    |> Req.request()
  end
end
