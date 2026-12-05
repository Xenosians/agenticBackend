defmodule ItsmBackend.Surreal.LateAnswerTest do
  # Live, 5 Dec 2026: a SurrealDB answer that came after the HTTP client's receive timeout stayed on the pooled
  # connection (Finch 0.23 with Mint 1.11 returned the connection to the pool still open). The next storage call
  # on that connection read the old answer and raised CaseClauseError {:status, ref, 200}: GET /api/v2/jobs/:id
  # answered 500 and the job queue worker restarted (13 times in the live log). Storage uses Req's default
  # connection pool, so the pool must close a connection whose answer it gave up on (Finch 0.24.0, #397).
  use ExUnit.Case, async: true

  setup do
    server =
      start_supervised!(
        {Bandit,
         plug: {ItsmBackendWeb.LateAnswerPlug, %{late_id: 1, delay_ms: 400}},
         port: 0,
         ip: {127, 0, 0, 1}}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    %{url: "http://127.0.0.1:#{port}/rpc"}
  end

  test "a request after a timed-out one gets its own answer, never the late one", %{url: url} do
    assert {:error, %Req.TransportError{reason: :timeout}} =
             Req.post(url, json: %{"id" => 1}, receive_timeout: 100, retry: false)

    # The late answer to request 1 is still on its way; request 2 must not read it.
    assert {:ok, %Req.Response{status: 200, body: "answer to 2"}} =
             Req.post(url, json: %{"id" => 2}, receive_timeout: 2_000, retry: false)
  end
end
