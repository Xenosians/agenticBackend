defmodule ItsmBackendWeb.TicketQueueControllerTest do
  @moduledoc """
  The owner's Auto-work panel (owner, 15 Dec 2026: tickets run through a queue the owner switches on or off,
  with automatic completion). Phoenix passes each request to the AI for the session's own account only, checks
  every field before it leaves, sends a change once, and passes on only the AI's named refusals.
  """
  use ItsmBackendWeb.ConnCase, async: false

  alias ItsmBackend.AIClient.Mock
  alias ItsmBackendWeb.AuthTestSupport

  @status %{
    "schema" => "janus-ticket-queue.v1",
    "enabled" => true,
    "auto_complete" => false,
    "paused" => false,
    "running" => true,
    "entries" => [%{"id" => "0123456789ab", "ticket_key" => "SUP-41", "state" => "queued"}]
  }

  defmodule Client do
    @moduledoc false
    def ticket_queue_status(owner) do
      send(self(), {:status, owner})
      Process.get(:answer)
    end

    def ticket_queue_command(owner, command, body) do
      send(self(), {:command, owner, command, body})
      Process.get(:answer)
    end

    def run(_, _), do: {:error, :unsupported_request}
    def execute_job(_, _, _, _), do: {:error, :unsupported_request}
    def approve(_, _ \\ nil), do: {:error, :unsupported_request}
    def reject(_), do: {:error, :unsupported_request}
    def health, do: {:ok, %{status: "ok"}}
    def ready, do: {:ok, %{status: "ready"}}
  end

  setup do
    previous = Application.get_env(:itsm_backend, :ai_client)
    Application.put_env(:itsm_backend, :ai_client, Client)
    on_exit(fn -> Application.put_env(:itsm_backend, :ai_client, previous) end)
    %{owner: AuthTestSupport.authenticated_identity!()}
  end

  test "the panel requires a signed-in account", %{conn: conn} do
    Process.put(:answer, {:ok, @status})
    assert conn |> get("/api/v1/ticket-queue") |> json_response(401)
    refute_received {:status, _}
  end

  test "the status is read for the session's own account, never one the browser names", %{
    owner: owner
  } do
    Process.put(:answer, {:ok, @status})

    assert owner |> conn_for() |> get("/api/v1/ticket-queue?owner=mallory") |> json_response(200) ==
             @status

    user_id = owner.user["user_id"]
    assert_received {:status, ^user_id}
  end

  test "each change sends only its own checked fields, for the session's account", %{owner: owner} do
    user_id = owner.user["user_id"]
    Process.put(:answer, {:ok, %{"ok" => true}})

    for {path, body, command, sent} <- [
          {"/api/v1/ticket-queue/config",
           %{"enabled" => true, "auto_complete" => false, "owner" => "mallory"}, "config",
           %{"enabled" => true, "auto_complete" => false}},
          {"/api/v1/ticket-queue/config", %{"paused" => true, "max_attempts" => 3}, "config",
           %{"paused" => true, "max_attempts" => 3}},
          {"/api/v1/ticket-queue/enqueue", %{"ticket_key" => "SUP-41", "extra" => "x"}, "enqueue",
           %{"ticket_key" => "SUP-41"}},
          {"/api/v1/ticket-queue/entries/retry", %{"entry_id" => "0123456789ab"}, "retry",
           %{"entry_id" => "0123456789ab"}},
          {"/api/v1/ticket-queue/entries/cancel", %{"entry_id" => "0123456789ab"}, "cancel",
           %{"entry_id" => "0123456789ab"}},
          {"/api/v1/ticket-queue/entries/complete", %{"entry_id" => "0123456789ab"}, "complete",
           %{"entry_id" => "0123456789ab"}}
        ] do
      assert owner |> conn_for() |> post(path, body) |> json_response(200) == %{"ok" => true}
      assert_received {:command, ^user_id, ^command, ^sent}
    end
  end

  test "a malformed change never reaches the AI", %{owner: owner} do
    for {path, body} <- [
          {"/api/v1/ticket-queue/config", %{}},
          {"/api/v1/ticket-queue/config", %{"enabled" => "yes"}},
          {"/api/v1/ticket-queue/config", %{"max_attempts" => 9}},
          {"/api/v1/ticket-queue/config", %{"done_status" => String.duplicate("x", 61)}},
          {"/api/v1/ticket-queue/enqueue", %{"ticket_key" => "sup 41; drop"}},
          {"/api/v1/ticket-queue/enqueue",
           %{"ticket_key" => "SUP-41", "request" => String.duplicate("x", 601)}},
          {"/api/v1/ticket-queue/entries/retry", %{"entry_id" => "../etc"}},
          {"/api/v1/ticket-queue/entries/cancel", %{}}
        ] do
      assert owner |> conn_for() |> post(path, body) |> json_response(422) ==
               %{"error" => "invalid_ticket_queue_request"}
    end

    refute_received {:command, _, _, _}
  end

  test "the AI's named refusals reach the panel with their fixed message; others are unavailable",
       %{owner: owner} do
    Process.put(
      :answer,
      {:error,
       {:ai_service_error, 403,
        %{
          "error" => "ticket_queue_owner_only",
          "message" => "Only the machine owner steers ticket automation."
        }}}
    )

    assert owner |> conn_for() |> get("/api/v1/ticket-queue") |> json_response(403) == %{
             "error" => "ticket_queue_owner_only",
             "message" => "Only the machine owner steers ticket automation."
           }

    Process.put(
      :answer,
      {:error,
       {:ai_service_error, 409,
        %{"error" => "ticket_already_queued", "message" => "SUP-41 is queued."}}}
    )

    assert owner
           |> conn_for()
           |> post("/api/v1/ticket-queue/enqueue", %{"ticket_key" => "SUP-41"})
           |> json_response(409) == %{
             "error" => "ticket_already_queued",
             "message" => "SUP-41 is queued."
           }

    Process.put(
      :answer,
      {:error,
       {:ai_service_error, 500, %{"error" => "boom", "message" => "https://secret.example/x"}}}
    )

    assert owner |> conn_for() |> get("/api/v1/ticket-queue") |> json_response(503) ==
             %{"error" => "ticket_queue_unavailable"}

    Process.put(:answer, {:error, {:request_failed, :timeout}})

    assert owner
           |> conn_for()
           |> post("/api/v1/ticket-queue/entries/retry", %{"entry_id" => "0123456789ab"})
           |> json_response(503) == %{"error" => "ticket_queue_unavailable"}
  end

  test "an AI without the queue is unavailable, not empty", %{owner: owner} do
    Application.put_env(:itsm_backend, :ai_client, Mock)

    assert owner |> conn_for() |> get("/api/v1/ticket-queue") |> json_response(503) ==
             %{"error" => "ticket_queue_unavailable"}
  end

  test "a cookie session needs the CSRF token for a change", %{owner: owner} do
    Process.put(:answer, {:ok, %{"ok" => true}})

    cookie =
      build_conn()
      |> put_req_cookie(ItsmBackend.RuntimeConfig.auth!().cookie_name, owner.auth.raw_token)

    assert json_response(post(cookie, "/api/v1/ticket-queue/config", %{"enabled" => true}), 403)[
             "error"
           ] ==
             "csrf_failed"

    refute_received {:command, _, _, _}

    assert cookie
           |> put_req_header("x-csrf-token", owner.auth.csrf_token)
           |> post("/api/v1/ticket-queue/config", %{"enabled" => true})
           |> json_response(200) == %{"ok" => true}
  end

  defp conn_for(identity),
    do: build_conn() |> AuthTestSupport.bearer_conn(identity.auth.raw_token)
end
