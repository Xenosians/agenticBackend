defmodule ItsmBackendWeb.AutomationControllerTest do
  use ItsmBackendWeb.ConnCase, async: false

  alias ItsmBackend.AIClient.Mock
  alias ItsmBackendWeb.AuthTestSupport

  @board %{
    "owner" => true,
    "paused" => nil,
    "recent" => [%{"id" => "abc123def456", "action" => "ci_passed", "undoable" => false}],
    "schedule" => [%{"kind" => "qa", "every_seconds" => 1200.0, "due_in_seconds" => 30.0}]
  }

  defmodule Client do
    @moduledoc false
    def automation_board(owner) do
      send(self(), {:board_owner, owner})
      Process.get(:board_answer)
    end

    def automation_command(owner, command, body) do
      send(self(), {:command, owner, command, body})
      Process.get(:command_answer)
    end

    def run(_, _), do: {:error, :unsupported_request}
    def execute_job(_, _, _, _), do: {:error, :unsupported_request}
    def approve(_), do: {:error, :unsupported_request}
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

  test "the board requires a signed-in account", %{conn: conn} do
    Process.put(:board_answer, {:ok, @board})
    assert conn |> get("/api/v1/automation") |> json_response(401)
  end

  test "the owner gets the board, read for the session's own account", %{owner: owner} do
    Process.put(:board_answer, {:ok, @board})

    assert owner
           |> conn_for()
           |> get("/api/v1/automation?owner=someone-else")
           |> json_response(200) ==
             @board

    user_id = owner.user["user_id"]
    assert_received {:board_owner, ^user_id}
  end

  test "another account is told the automation is the owner's", %{owner: owner} do
    Process.put(
      :board_answer,
      {:error, {:ai_service_error, 403, %{"detail" => "automation_owner_only"}}}
    )

    assert owner |> conn_for() |> get("/api/v1/automation") |> json_response(403) ==
             %{"error" => "automation_owner_only"}
  end

  test "an AI without the board is unavailable, not empty", %{owner: owner} do
    Application.put_env(:itsm_backend, :ai_client, Mock)

    assert owner |> conn_for() |> get("/api/v1/automation") |> json_response(503) ==
             %{"error" => "automation_unavailable"}
  end

  test "pause, resume and undo need CSRF and send only their own fields", %{owner: owner} do
    Process.put(:command_answer, {:ok, %{"paused" => %{"by" => "x", "reason" => "maintenance"}}})
    user_id = owner.user["user_id"]

    # A bearer session (no cookie) is not CSRF-bound, so these reach the AI; cookie sessions need the token.
    assert owner
           |> conn_for()
           |> post("/api/v1/automation/pause", %{"reason" => "maintenance", "owner" => "mallory"})
           |> json_response(200) == %{"paused" => %{"by" => "x", "reason" => "maintenance"}}

    assert_received {:command, ^user_id, "pause", %{"reason" => "maintenance"}}

    Process.put(:command_answer, {:ok, %{"paused" => nil}})
    owner |> conn_for() |> post("/api/v1/automation/resume", %{}) |> json_response(200)
    assert_received {:command, ^user_id, "resume", %{}}

    Process.put(:command_answer, {:ok, %{"ok" => true, "undone" => "abc123def456"}})

    owner
    |> conn_for()
    |> post("/api/v1/automation/undo", %{"action_id" => "abc123def456"})
    |> json_response(200)

    assert_received {:command, ^user_id, "undo", %{"action_id" => "abc123def456"}}
  end

  test "a malformed command never reaches the AI", %{owner: owner} do
    for {path, body} <- [
          {"/api/v1/automation/pause", %{"reason" => ""}},
          {"/api/v1/automation/pause", %{"reason" => String.duplicate("x", 301)}},
          {"/api/v1/automation/undo", %{"action_id" => "../etc"}}
        ] do
      assert owner |> conn_for() |> post(path, body) |> json_response(422) ==
               %{"error" => "invalid_automation_request"}
    end

    refute_received {:command, _, _, _}
  end

  test "a refused undo keeps its reason", %{owner: owner} do
    Process.put(:command_answer, {:error, {:ai_service_error, 409, %{"detail" => "not_serving"}}})

    assert owner
           |> conn_for()
           |> post("/api/v1/automation/undo", %{"action_id" => "abc123def456"})
           |> json_response(409) == %{
             "error" => "automation_undo_refused",
             "reason" => "not_serving"
           }
  end

  defp conn_for(identity),
    do: build_conn() |> AuthTestSupport.bearer_conn(identity.auth.raw_token)
end
