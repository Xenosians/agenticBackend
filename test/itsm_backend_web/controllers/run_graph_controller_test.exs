defmodule ItsmBackendWeb.RunGraphControllerTest do
  # Owner, 22 Dec 2026: "langgraph (... for visualizing why steps of the LLM thinking ...) if not make something
  # simillar ... that can fit into our system". Phoenix forwards the signed-in account's run-graph reads to the AI;
  # the owner always comes from the session, a job id only when it is a checked 32-hex id.
  use ItsmBackendWeb.ConnCase, async: false

  alias ItsmBackend.AIClient.Mock
  alias ItsmBackendWeb.AuthTestSupport

  @graph %{
    "schema" => "janus-run-graph.v1",
    "nodes" => [%{"id" => "router", "description" => "The hub model plans delegations"}],
    "edges" => [%{"source" => "router", "target" => "specialist", "when" => "valid plan"}],
    "mermaid" => "flowchart TD"
  }
  @traces %{
    "enabled" => true,
    "traces" => [
      %{"schema" => "janus-run-trace.v1", "job_id" => String.duplicate("a", 32), "spans" => []}
    ]
  }
  @job String.duplicate("b", 32)

  defmodule Client do
    @moduledoc false
    def run_graph, do: Process.get(:graph_answer)

    def run_graph_traces(owner, filters) do
      send(self(), {:traces_read, owner, filters})
      Process.get(:traces_answer)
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
    assert conn |> get("/api/v1/run-graph") |> json_response(401)
    assert build_conn() |> get("/api/v1/run-graph/traces") |> json_response(401)
    refute_received {:traces_read, _, _}
  end

  test "the graph is the AI's export", %{owner: owner} do
    Process.put(:graph_answer, {:ok, @graph})
    assert owner |> conn_for() |> get("/api/v1/run-graph") |> json_response(200) == @graph
  end

  test "traces are read for the session's account only, with a bounded limit and a checked job id",
       %{owner: owner} do
    Process.put(:traces_answer, {:ok, @traces})

    assert owner
           |> conn_for()
           |> get("/api/v1/run-graph/traces?owner=someone-else&job_id=#{@job}&limit=5&x=1")
           |> json_response(200) == @traces

    user_id = owner.user["user_id"]
    assert_received {:traces_read, ^user_id, filters}
    assert filters == %{"job_id" => @job, "limit" => "5"}
  end

  test "a malformed job id or limit is refused before the AI is asked", %{owner: owner} do
    for query <- [
          "job_id=../x",
          "job_id=#{String.duplicate("g", 32)}",
          "limit=0",
          "limit=201",
          "limit=x"
        ] do
      assert owner |> conn_for() |> get("/api/v1/run-graph/traces?#{query}") |> json_response(422) ==
               %{"error" => "filter_invalid"}
    end

    refute_received {:traces_read, _, _}
  end

  test "an AI failure or a client without the callbacks is 'unavailable'", %{owner: owner} do
    Process.put(:traces_answer, {:error, {:request_failed, :timeout}})

    assert owner |> conn_for() |> get("/api/v1/run-graph/traces") |> json_response(503) ==
             %{"error" => "run_graph_unavailable"}

    Application.put_env(:itsm_backend, :ai_client, Mock)

    assert owner |> conn_for() |> get("/api/v1/run-graph") |> json_response(503) ==
             %{"error" => "run_graph_unavailable"}
  end

  defp conn_for(identity),
    do: build_conn() |> AuthTestSupport.bearer_conn(identity.auth.raw_token)
end
