defmodule ItsmBackend.AIClient.HTTPTest do
  use ExUnit.Case, async: false

  alias ItsmBackend.AIClient.HTTP

  test "workflow execution transports the exact contract and digest to the AI service" do
    binding = ItsmBackend.WorkflowContractFixture.binding()
    context = [%{"role" => "user", "content" => "Reviewed context"}]

    Req.Test.expect(__MODULE__, fn conn ->
      assert conn.body_params["workflow_contract"] == binding["workflow_contract"]
      assert conn.body_params["workflow_contract_hash"] == binding["workflow_contract_hash"]
      assert conn.body_params["context"] == context

      json_response(conn, 202, %{
        job_id: "workflow-job",
        attempt: 2,
        status: "accepted",
        duplicate: false
      })
    end)

    assert {:ok, _} =
             HTTP.execute_job(
               "workflow-job",
               2,
               "owner",
               "Perform reviewed request",
               context,
               binding
             )
  end

  test "Proxmox dashboard reads use the internal token and dedicated API path" do
    Application.put_env(:itsm_backend, :internal_job_token, "test-internal-token")

    Req.Test.expect(__MODULE__, fn conn ->
      assert conn.method == "GET"
      assert conn.request_path == "/internal/v1/proxmox/overview"
      assert Plug.Conn.get_req_header(conn, "x-internal-token") == ["test-internal-token"]
      # The signed-in account, so the AI reads that account's own Proxmox link.
      assert conn.query_params == %{"owner" => "owner-1"}
      json_response(conn, 200, %{"ok" => true, "provider" => "proxmox"})
    end)

    assert {:ok, %{"ok" => true, "provider" => "proxmox"}} = HTTP.proxmox_overview("owner-1")
  end

  test "a workflow check posts only the definition, with the internal token" do
    Application.put_env(:itsm_backend, :internal_job_token, "test-internal-token")
    definition = %{"version" => 1, "steps" => []}

    Req.Test.expect(__MODULE__, fn conn ->
      assert conn.method == "POST"
      assert conn.request_path == "/internal/v1/workflows/check"
      assert Plug.Conn.get_req_header(conn, "x-internal-token") == ["test-internal-token"]
      assert conn.body_params == %{"definition" => definition}
      json_response(conn, 200, %{"runnable" => true})
    end)

    assert {:ok, %{"runnable" => true}} = HTTP.check_workflow(definition)

    refusal = %{"detail" => %{"code" => "workflow_dependency_not_supported", "message" => "m"}}
    Req.Test.expect(__MODULE__, fn conn -> json_response(conn, 422, refusal) end)
    assert {:error, {:ai_service_error, 422, ^refusal}} = HTTP.check_workflow(definition)
  end

  test "the automation board names the signed-in account and uses the internal token" do
    Application.put_env(:itsm_backend, :internal_job_token, "test-internal-token")

    Req.Test.expect(__MODULE__, fn conn ->
      assert conn.method == "GET"
      assert conn.request_path == "/internal/v1/automation/board"
      assert Plug.Conn.get_req_header(conn, "x-internal-token") == ["test-internal-token"]
      assert conn.query_params == %{"owner" => "owner-1"}
      json_response(conn, 200, %{"owner" => true, "recent" => []})
    end)

    assert {:ok, %{"owner" => true}} = HTTP.automation_board("owner-1")
  end

  test "an automation command posts only its own fields and the signed-in account" do
    Application.put_env(:itsm_backend, :internal_job_token, "test-internal-token")

    Req.Test.expect(__MODULE__, fn conn ->
      assert conn.method == "POST"
      assert conn.request_path == "/internal/v1/automation/undo"
      assert conn.body_params == %{"owner" => "owner-1", "action_id" => "abc123"}
      json_response(conn, 409, %{"detail" => "not_serving"})
    end)

    assert {:error, {:ai_service_error, 409, %{"detail" => "not_serving"}}} =
             HTTP.automation_command("owner-1", "undo", %{"action_id" => "abc123"})
  end

  test "the tailnet overview names the signed-in account" do
    Application.put_env(:itsm_backend, :internal_job_token, "test-internal-token")

    Req.Test.expect(__MODULE__, fn conn ->
      assert conn.request_path == "/internal/v1/tailnet/overview"
      assert conn.query_params == %{"owner" => "owner-1"}
      json_response(conn, 200, %{"ok" => true, "provider" => "tailscale"})
    end)

    assert {:ok, %{"provider" => "tailscale"}} = HTTP.tailnet_overview("owner-1")
  end

  test "Proxmox backups and disk health use the internal token and their own API path" do
    Application.put_env(:itsm_backend, :internal_job_token, "test-internal-token")

    Req.Test.expect(__MODULE__, fn conn ->
      assert conn.method == "GET"
      assert conn.request_path == "/internal/v1/proxmox/health"
      assert Plug.Conn.get_req_header(conn, "x-internal-token") == ["test-internal-token"]
      assert conn.query_params == %{"owner" => "owner-1"}
      json_response(conn, 200, %{"schema" => "proxmox-health.v1"})
    end)

    assert {:ok, %{"schema" => "proxmox-health.v1"}} = HTTP.proxmox_health("owner-1")

    Req.Test.expect(__MODULE__, fn conn ->
      json_response(conn, 502, %{"error" => "proxmox_read_failed"})
    end)

    assert {:error, {:ai_service_error, 502, %{"error" => "proxmox_read_failed"}}} =
             HTTP.proxmox_health("owner-1")
  end

  # ------------------------------------------------------------
  # Test configuration + Req transport isolation
  # ------------------------------------------------------------

  setup context do
    previous_options =
      Req.default_options()

    previous_ai_service =
      Application.get_env(
        :itsm_backend,
        :ai_service
      )

    previous_internal_token = Application.get_env(:itsm_backend, :internal_job_token)

    Application.put_env(
      :itsm_backend,
      :ai_service,
      base_url: "http://ai-service.test",
      run_timeout_ms: 120_000,
      execute_timeout_ms: 8_000,
      health_timeout_ms: 2_000,
      ready_timeout_ms: 3_000
    )

    Req.Test.set_req_test_from_context(context)

    Req.Test.verify_on_exit!(context)

    Req.default_options(
      Keyword.put(
        previous_options,
        :plug,
        {Req.Test, __MODULE__}
      )
    )

    on_exit(fn ->
      Req.default_options(previous_options)

      restore_config(
        :ai_service,
        previous_ai_service
      )

      restore_config(:internal_job_token, previous_internal_token)
    end)

    :ok
  end

  # ------------------------------------------------------------
  # Valid request + valid acknowledgement
  # ------------------------------------------------------------

  test "execute_job sends the canonical payload and accepts a correlated acknowledgement" do
    Req.Test.expect(
      __MODULE__,
      fn conn ->
        assert conn.method ==
                 "POST"

        assert conn.request_path ==
                 "/v1/jobs/execute"

        assert conn.body_params == %{
                 "job_id" => "job-123",
                 "attempt" => 1,
                 "user_id" => "jdoe",
                 "message" => "Check account."
               }

        json_response(
          conn,
          202,
          %{
            job_id: "job-123",
            attempt: 1,
            status: "accepted",
            duplicate: false
          }
        )
      end
    )

    assert {:ok,
            %{
              "job_id" => "job-123",
              "attempt" => 1,
              "status" => "accepted",
              "duplicate" => false
            }} =
             HTTP.execute_job(
               "job-123",
               1,
               "jdoe",
               "Check account."
             )
  end

  # ------------------------------------------------------------
  # Invalid outbound request
  # ------------------------------------------------------------

  test "execute_job rejects an invalid request before transport" do
    assert {:error,
            {
              :invalid_ai_job_execute_request,
              errors
            }} =
             HTTP.execute_job(
               "job-123",
               0,
               "jdoe",
               "Check account."
             )

    assert is_list(errors)
    assert errors != []
  end

  # ------------------------------------------------------------
  # Malformed acknowledgement
  # ------------------------------------------------------------

  test "execute_job rejects an acknowledgement that violates the canonical schema" do
    Req.Test.expect(
      __MODULE__,
      fn conn ->
        json_response(
          conn,
          202,
          %{
            job_id: "job-123",
            attempt: 1,
            status: "accepted"
          }
        )
      end
    )

    assert {:error,
            {
              :invalid_ai_job_ack,
              :contract_violation,
              errors
            }} =
             HTTP.execute_job(
               "job-123",
               1,
               "jdoe",
               "Check account."
             )

    assert is_list(errors)
    assert errors != []
  end

  # ------------------------------------------------------------
  # Semantically stale / wrong acknowledgement
  # ------------------------------------------------------------

  test "execute_job rejects an acknowledgement for another attempt" do
    Req.Test.expect(
      __MODULE__,
      fn conn ->
        json_response(
          conn,
          202,
          %{
            job_id: "job-123",
            attempt: 2,
            status: "accepted",
            duplicate: false
          }
        )
      end
    )

    assert {:error,
            {
              :invalid_ai_job_ack,
              :attempt_mismatch,
              1,
              2
            }} =
             HTTP.execute_job(
               "job-123",
               1,
               "jdoe",
               "Check account."
             )
  end

  # ------------------------------------------------------------
  # Response helper
  # ------------------------------------------------------------

  test "approval decisions authenticate the internal request and send only the stored id" do
    for decision <- [:approve, :reject] do
      Req.Test.expect(__MODULE__, fn conn ->
        assert conn.method == "POST"
        assert conn.request_path == "/v1/approvals/approval-123/#{decision}"

        assert Plug.Conn.get_req_header(conn, "x-internal-token") ==
                 [ItsmBackend.RuntimeConfig.internal_job_token!()]

        json_response(conn, 200, %{"approval_id" => "approval-123"})
      end)

      assert {:ok, %{"approval_id" => "approval-123"}} = apply(HTTP, decision, ["approval-123"])
    end
  end

  test "a transient rejection service error is returned without an automatic retry" do
    Req.Test.expect(__MODULE__, fn conn ->
      assert conn.request_path == "/v1/approvals/approval-123/reject"
      json_response(conn, 503, %{"error" => "temporarily_unavailable"})
    end)

    assert {:error, {:ai_service_error, 503, _}} = HTTP.reject("approval-123")
  end

  # Health probes answer the caller's own liveness check: one bounded attempt each.
  # An unreachable or unavailable AI service is reported at once, never retried.
  for {probe, path} <- [health: "/health", ready: "/ready", integrations: "/v1/integrations"] do
    test "#{probe} reports a refused connection after one attempt" do
      Req.Test.expect(__MODULE__, 1, &Req.Test.transport_error(&1, :econnrefused))

      assert {:error, {:request_failed, %Req.TransportError{reason: :econnrefused}}} =
               apply(HTTP, unquote(probe), [])
    end

    test "#{probe} reports an unavailable service after one attempt" do
      Req.Test.expect(__MODULE__, 1, fn conn ->
        assert conn.request_path == unquote(path)
        json_response(conn, 503, %{"status" => "starting"})
      end)

      assert {:error, {:ai_service_error, 503, _}} = apply(HTTP, unquote(probe), [])
    end
  end

  test "a synchronous run that fails to connect is not resubmitted" do
    Req.Test.expect(__MODULE__, 1, &Req.Test.transport_error(&1, :econnrefused))

    assert {:error, {:request_failed, %Req.TransportError{reason: :econnrefused}}} =
             HTTP.run("jdoe", "Check account.")
  end

  test "integrations carries the internal token" do
    Req.Test.expect(__MODULE__, fn conn ->
      assert conn.request_path == "/v1/integrations"

      assert Plug.Conn.get_req_header(conn, "x-internal-token") == [
               ItsmBackend.RuntimeConfig.internal_job_token!()
             ]

      json_response(conn, 200, %{"integrations" => []})
    end)

    assert {:ok, %{"integrations" => []}} = HTTP.integrations()
  end

  defp json_response(
         conn,
         status,
         body
       ) do
    encoded =
      Jason.encode!(body)

    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(
      status,
      encoded
    )
  end

  # ------------------------------------------------------------
  # Configuration restoration
  # ------------------------------------------------------------

  defp restore_config(
         key,
         nil
       ) do
    Application.delete_env(
      :itsm_backend,
      key
    )
  end

  defp restore_config(
         key,
         value
       ) do
    Application.put_env(
      :itsm_backend,
      key,
      value
    )
  end
end
