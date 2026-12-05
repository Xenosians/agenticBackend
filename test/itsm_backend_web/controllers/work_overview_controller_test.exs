defmodule ItsmBackendWeb.WorkOverviewControllerTest do
  # Owner decisions 4 Dec 2026: a Tasks list of Jira tickets (mine plus unassigned open service-desk tickets,
  # filterable by status/project) and an IT assets inventory (search, owner, status). Both are read-only reads the
  # AI makes; Phoenix forwards only bounded filters and only the AI's fixed refusal codes.
  use ItsmBackendWeb.ConnCase, async: false

  alias ItsmBackend.AIClient.Mock
  alias ItsmBackendWeb.AuthTestSupport

  @tickets %{
    "ok" => true,
    "schema" => "tickets-overview.v1",
    "tickets" => [
      %{"key" => "SUP-26", "summary" => "Matrix request", "status" => "Waiting for support"}
    ],
    "count" => 1,
    "truncated" => false
  }

  @assets %{
    "ok" => true,
    "schema" => "assets-overview.v1",
    "assets" => [%{"asset_id" => "LAPTOP-001", "name" => "Laptop", "status" => "in_use"}],
    "count" => 1,
    "truncated" => false
  }

  defmodule Client do
    @moduledoc false
    def tickets_overview(owner, filters) do
      send(self(), {:tickets_read, owner, filters})
      Process.get(:tickets_answer)
    end

    def assets_overview(owner, filters) do
      send(self(), {:assets_read, owner, filters})
      Process.get(:assets_answer)
    end

    def ticket_work_plan(owner, key) do
      send(self(), {:work_plan_read, owner, key})
      Process.get(:work_plan_answer)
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

  test "both reads require a signed-in account", %{conn: conn} do
    assert conn |> get("/api/v1/tickets/overview") |> json_response(401)
    assert build_conn() |> get("/api/v1/assets/overview") |> json_response(401)
    refute_received {:tickets_read, _, _}
  end

  test "the ticket queue is the AI's read, for the session's account, with only known filters", %{
    owner: owner
  } do
    Process.put(:tickets_answer, {:ok, @tickets})

    assert owner
           |> conn_for()
           |> get("/api/v1/tickets/overview?status=Pending&project=SUP&owner=someone-else&jql=x")
           |> json_response(200) == @tickets

    user_id = owner.user["user_id"]
    assert_received {:tickets_read, ^user_id, filters}
    assert filters == %{"status" => "Pending", "project" => "SUP"}
  end

  test "the asset inventory is the AI's read with only known filters", %{owner: owner} do
    Process.put(:assets_answer, {:ok, @assets})

    assert owner
           |> conn_for()
           |> get("/api/v1/assets/overview?text=laptop&status=in_use&sql=drop")
           |> json_response(200) == @assets

    assert_received {:assets_read, _owner, filters}
    assert filters == %{"text" => "laptop", "status" => "in_use"}
  end

  test "an overlong filter is refused before the AI is asked", %{owner: owner} do
    assert owner
           |> conn_for()
           |> get("/api/v1/tickets/overview?status=" <> String.duplicate("x", 101))
           |> json_response(422) == %{"error" => "filter_invalid"}

    refute_received {:tickets_read, _, _}
  end

  test "the AI's named refusals pass through; anything else is unavailable", %{owner: owner} do
    for {answer, status, body} <- [
          {{:error, {:ai_service_error, 503, %{"error" => "tickets_not_configured"}}}, 503,
           %{"error" => "tickets_not_configured"}},
          {{:error, {:ai_service_error, 422, %{"error" => "tickets_filter_invalid"}}}, 422,
           %{"error" => "tickets_filter_invalid"}},
          {{:error,
            {:ai_service_error, 502,
             %{
               "error" => "tickets_read_failed",
               "message" => "Jira authentication or authorization failed."
             }}}, 503,
           %{
             "error" => "tickets_read_failed",
             "message" => "Jira authentication or authorization failed."
           }},
          {{:error, {:ai_service_error, 502, %{"error" => "<b>x</b>"}}}, 503,
           %{"error" => "tickets_unavailable"}},
          {{:error, {:request_failed, :timeout}}, 503, %{"error" => "tickets_unavailable"}}
        ] do
      Process.put(:tickets_answer, answer)

      assert owner |> conn_for() |> get("/api/v1/tickets/overview") |> json_response(status) ==
               body
    end
  end

  test "an AI without the reads is unavailable, not empty", %{owner: owner} do
    Application.put_env(:itsm_backend, :ai_client, Mock)

    assert owner |> conn_for() |> get("/api/v1/tickets/overview") |> json_response(503) ==
             %{"error" => "tickets_unavailable"}

    assert owner |> conn_for() |> get("/api/v1/assets/overview") |> json_response(503) ==
             %{"error" => "assets_unavailable"}
  end

  # Owner decision 4 Dec 2026: "Janus shows the plan and the exact request it will run; a 'Do it' button sends
  # that request (editable first), then the usual approvals". The plan is the AI's read of one ticket.
  @plan %{
    "ok" => true,
    "schema" => "ticket-work-plan.v1",
    "ticket" => %{"key" => "SUP-24", "summary" => "User needs 5 new email addresses"},
    "plan" => "Create the five mailboxes, then comment the addresses on SUP-24.",
    "request" => "Create five mailboxes for SUP-24, then comment the result on SUP-24.",
    "drafted_by" => "model"
  }

  test "a ticket's work plan is the AI's read for the session's account, key upcased", %{
    owner: owner
  } do
    Process.put(:work_plan_answer, {:ok, @plan})

    assert owner
           |> conn_for()
           |> get("/api/v1/tickets/sup-24/work-plan?owner=x")
           |> json_response(200) ==
             @plan

    user_id = owner.user["user_id"]
    assert_received {:work_plan_read, ^user_id, "SUP-24"}
  end

  test "a value that is not a ticket key is refused before the AI is asked", %{owner: owner} do
    for key <- ["SUP-0", "not-a-key", "SUP-24%3Bx", "SUP", String.duplicate("A", 12) <> "-1"] do
      assert owner |> conn_for() |> get("/api/v1/tickets/#{key}/work-plan") |> json_response(422) ==
               %{"error" => "ticket_key_invalid"}
    end

    refute_received {:work_plan_read, _, _}
  end

  test "the work plan's named refusals pass through; anything else is unavailable", %{
    owner: owner
  } do
    for {answer, status, body} <- [
          {{:error, {:ai_service_error, 404, %{"error" => "ticket_not_found"}}}, 404,
           %{"error" => "ticket_not_found"}},
          {{:error, {:ai_service_error, 503, %{"error" => "tickets_not_configured"}}}, 503,
           %{"error" => "tickets_not_configured"}},
          {{:error,
            {:ai_service_error, 502,
             %{"error" => "tickets_read_failed", "message" => "Jira could not be read just now."}}},
           503,
           %{"error" => "tickets_read_failed", "message" => "Jira could not be read just now."}},
          {{:error, {:ai_service_error, 500, %{"error" => "<b>x</b>"}}}, 503,
           %{"error" => "tickets_unavailable"}},
          {{:error, {:request_failed, :timeout}}, 503, %{"error" => "tickets_unavailable"}}
        ] do
      Process.put(:work_plan_answer, answer)

      assert owner
             |> conn_for()
             |> get("/api/v1/tickets/SUP-24/work-plan")
             |> json_response(status) ==
               body
    end
  end

  test "the work plan needs a signed-in account and an AI that offers it", %{owner: owner} do
    assert build_conn() |> get("/api/v1/tickets/SUP-24/work-plan") |> json_response(401)
    Application.put_env(:itsm_backend, :ai_client, Mock)

    assert owner |> conn_for() |> get("/api/v1/tickets/SUP-24/work-plan") |> json_response(503) ==
             %{"error" => "tickets_unavailable"}
  end

  defp conn_for(identity),
    do: build_conn() |> AuthTestSupport.bearer_conn(identity.auth.raw_token)
end
