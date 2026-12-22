defmodule ItsmBackend.AIClient.HTTP do
  @behaviour ItsmBackend.AIClient

  alias ItsmBackend.AIClient.JobContract
  alias ItsmBackend.RuntimeConfig
  alias ItsmBackend.AIClient.Transport

  # ------------------------------------------------------------
  # Transitional synchronous execution
  # ------------------------------------------------------------

  @impl true
  def run(
        user_id,
        message
      ) do
    config =
      RuntimeConfig.ai_service!()

    case Transport.post(
           "#{config.base_url}/v1/agent/run",
           headers: [{"x-internal-token", RuntimeConfig.internal_job_token!()}],
           json: %{
             user_id: user_id,
             message: message
           },
           receive_timeout: config.run_timeout_ms
         ) do
      {:ok, %{status: status, body: body}}
      when status in 200..299 ->
        {:ok, body}

      {:ok, %{status: status, body: body}} ->
        {:error,
         {
           :ai_service_error,
           status,
           body
         }}

      {:error, reason} ->
        {:error,
         {
           :request_failed,
           reason
         }}
    end
  end

  # ------------------------------------------------------------
  # Durable async job execution
  # Handshake #1
  # ------------------------------------------------------------

  @impl true
  def execute_job(job_id, attempt, user_id, message) do
    execute_job(job_id, attempt, user_id, message, [])
  end

  @impl true
  def execute_job(
        job_id,
        attempt,
        user_id,
        message,
        context
      ) do
    execute_job(job_id, attempt, user_id, message, context, nil)
  end

  @impl true
  def execute_job(job_id, attempt, user_id, message, context, workflow_binding) do
    with {:ok, payload} <-
           JobContract.build_execute_request(
             job_id,
             attempt,
             user_id,
             message,
             context,
             workflow_binding
           ) do
      execute_validated_job(job_id, attempt, payload)
    end
  end

  defp execute_validated_job(
         job_id,
         attempt,
         payload
       ) do
    config =
      RuntimeConfig.ai_service!()

    case Transport.post(
           "#{config.base_url}/v1/jobs/execute",
           headers: [{"x-internal-token", RuntimeConfig.internal_job_token!()}],
           json: payload,
           receive_timeout: config.execute_timeout_ms
         ) do
      {:ok,
       %{
         status: 202,
         body: body
       }} ->
        JobContract.validate_accepted(
          job_id,
          attempt,
          body
        )

      {:ok,
       %{
         status: status,
         body: body
       }}
      when status in 200..299 ->
        {:error,
         {
           :unexpected_ai_ack,
           status,
           body
         }}

      {:ok,
       %{
         status: status,
         body: body
       }} ->
        {:error,
         {
           :ai_service_error,
           status,
           body
         }}

      {:error, reason} ->
        {:error,
         {
           :request_failed,
           reason
         }}
    end
  end

  # ------------------------------------------------------------
  # Approval
  # ------------------------------------------------------------

  @impl true
  def approve(approval_id, confirm_name \\ nil) do
    approval_decision(approval_id, "approve", confirm_name)
  end

  @impl true
  def reject(approval_id) do
    approval_decision(approval_id, "reject")
  end

  defp approval_decision(approval_id, decision, confirm_name \\ nil) do
    config =
      RuntimeConfig.ai_service!()

    body =
      if is_binary(confirm_name), do: [json: %{confirm_name: confirm_name}], else: []

    case Transport.post(
           "#{config.base_url}/v1/approvals/#{URI.encode_www_form(approval_id)}/#{decision}",
           [
             headers: [{"x-internal-token", RuntimeConfig.internal_job_token!()}],
             receive_timeout: config.run_timeout_ms,
             retry: false
           ] ++ body
         ) do
      {:ok, %{status: status, body: body}}
      when status in 200..299 ->
        {:ok, body}

      {:ok, %{status: status, body: body}} ->
        {:error,
         {
           :ai_service_error,
           status,
           body
         }}

      {:error, reason} ->
        {:error,
         {
           :request_failed,
           reason
         }}
    end
  end

  # One read of an already decided approval's durable outcome; the AI never
  # decides or runs anything for it.
  @impl true
  def approval_outcome(approval_id) do
    config =
      RuntimeConfig.ai_service!()

    case Transport.get(
           "#{config.base_url}/v1/approvals/#{URI.encode_www_form(approval_id)}",
           headers: [{"x-internal-token", RuntimeConfig.internal_job_token!()}],
           receive_timeout: config.health_timeout_ms,
           retry: false
         ) do
      {:ok, %{status: status, body: body}} when status in 200..299 -> {:ok, body}
      {:ok, %{status: status, body: body}} -> {:error, {:ai_service_error, status, body}}
      {:error, reason} -> {:error, {:request_failed, reason}}
    end
  end

  # ------------------------------------------------------------
  # Cancel
  #
  # One bounded attempt: Phoenix has already recorded the cancel, and the
  # attempt's lease ends either way.
  # ------------------------------------------------------------

  @impl true
  def cancel_job(job_id, attempt) do
    config = RuntimeConfig.ai_service!()

    case Transport.post(
           "#{config.base_url}/v1/jobs/#{URI.encode_www_form(job_id)}/cancel",
           headers: [{"x-internal-token", RuntimeConfig.internal_job_token!()}],
           json: %{attempt: attempt},
           receive_timeout: config.health_timeout_ms,
           retry: false
         ) do
      {:ok, %{status: status, body: body}} when status in 200..299 -> {:ok, body}
      {:ok, %{status: status, body: body}} -> {:error, {:ai_service_error, status, body}}
      {:error, reason} -> {:error, {:request_failed, reason}}
    end
  end

  # ------------------------------------------------------------
  # Integration status
  #
  # Status probes (integrations, health, readiness) make one bounded
  # attempt. They answer a caller's own liveness or status check, so an
  # unreachable or starting AI service is reported at once as degraded
  # state; retrying inside the probe only stretches its latency past
  # the caller's timeout.
  # ------------------------------------------------------------

  @impl true
  def integrations do
    config = RuntimeConfig.ai_service!()

    case Transport.get(
           "#{config.base_url}/v1/integrations",
           headers: [{"x-internal-token", RuntimeConfig.internal_job_token!()}],
           receive_timeout: config.health_timeout_ms,
           retry: false
         ) do
      {:ok, %{status: status, body: body}} when status in 200..299 ->
        {:ok, body}

      {:ok, %{status: status, body: body}} ->
        {:error, {:ai_service_error, status, body}}

      {:error, reason} ->
        {:error, {:request_failed, reason}}
    end
  end

  @impl true
  def proxmox_overview(owner) do
    config = RuntimeConfig.ai_service!()

    case Transport.get(
           "#{config.base_url}/internal/v1/proxmox/overview",
           headers: [{"x-internal-token", RuntimeConfig.internal_job_token!()}],
           params: [owner: owner],
           receive_timeout: config.run_timeout_ms,
           retry: false
         ) do
      {:ok, %{status: status, body: body}} when status in 200..299 -> {:ok, body}
      {:ok, %{status: status, body: body}} -> {:error, {:ai_service_error, status, body}}
      {:error, reason} -> {:error, {:request_failed, reason}}
    end
  end

  @impl true
  def proxmox_health(owner) do
    config = RuntimeConfig.ai_service!()

    case Transport.get(
           "#{config.base_url}/internal/v1/proxmox/health",
           headers: [{"x-internal-token", RuntimeConfig.internal_job_token!()}],
           params: [owner: owner],
           receive_timeout: config.run_timeout_ms,
           retry: false
         ) do
      {:ok, %{status: status, body: body}} when status in 200..299 -> {:ok, body}
      {:ok, %{status: status, body: body}} -> {:error, {:ai_service_error, status, body}}
      {:error, reason} -> {:error, {:request_failed, reason}}
    end
  end

  @impl true
  def tailnet_overview(owner) do
    config = RuntimeConfig.ai_service!()

    case Transport.get(
           "#{config.base_url}/internal/v1/tailnet/overview",
           headers: [{"x-internal-token", RuntimeConfig.internal_job_token!()}],
           params: [owner: owner],
           receive_timeout: config.run_timeout_ms,
           retry: false
         ) do
      {:ok, %{status: status, body: body}} when status in 200..299 -> {:ok, body}
      {:ok, %{status: status, body: body}} -> {:error, {:ai_service_error, status, body}}
      {:error, reason} -> {:error, {:request_failed, reason}}
    end
  end

  @impl true
  def automation_board(owner) do
    config = RuntimeConfig.ai_service!()

    case Transport.get(
           "#{config.base_url}/internal/v1/automation/board",
           headers: [{"x-internal-token", RuntimeConfig.internal_job_token!()}],
           params: [owner: owner],
           receive_timeout: config.run_timeout_ms,
           retry: false
         ) do
      {:ok, %{status: status, body: body}} when status in 200..299 -> {:ok, body}
      {:ok, %{status: status, body: body}} -> {:error, {:ai_service_error, status, body}}
      {:error, reason} -> {:error, {:request_failed, reason}}
    end
  end

  @impl true
  def automation_command(owner, command, body) when command in ~w(pause resume undo) do
    config = RuntimeConfig.ai_service!()

    # One bounded attempt: a pause, resume or undo is never sent twice.
    case Transport.post(
           "#{config.base_url}/internal/v1/automation/#{command}",
           headers: [{"x-internal-token", RuntimeConfig.internal_job_token!()}],
           json: Map.put(body, "owner", owner),
           receive_timeout: config.run_timeout_ms,
           retry: false
         ) do
      {:ok, %{status: status, body: body}} when status in 200..299 -> {:ok, body}
      {:ok, %{status: status, body: body}} -> {:error, {:ai_service_error, status, body}}
      {:error, reason} -> {:error, {:request_failed, reason}}
    end
  end

  @impl true
  def tickets_overview(owner, filters), do: work_overview("tickets", owner, filters)

  @impl true
  def check_workflow(definition) do
    config = RuntimeConfig.ai_service!()

    # A read: the AI admits the definition against its registered specialists and changes nothing.
    case Transport.post(
           "#{config.base_url}/internal/v1/workflows/check",
           headers: [{"x-internal-token", RuntimeConfig.internal_job_token!()}],
           json: %{definition: definition},
           receive_timeout: config.health_timeout_ms,
           retry: false
         ) do
      {:ok, %{status: status, body: body}} when status in 200..299 -> {:ok, body}
      {:ok, %{status: status, body: body}} -> {:error, {:ai_service_error, status, body}}
      {:error, reason} -> {:error, {:request_failed, reason}}
    end
  end

  # ------------------------------------------------------------
  # Ticket auto-work queue (owner, 15 Dec 2026): one bounded attempt each. A lost
  # claim reply is recovered by the AI (the claim expires and comes back with the
  # same submission id), so nothing here is retried.
  # ------------------------------------------------------------

  @impl true
  def ticket_queue_claim, do: ticket_queue_post("claim", %{})

  @impl true
  def ticket_queue_bind(claim_token, job_id, chat_id),
    do: ticket_queue_post("bind", %{claim_token: claim_token, job_id: job_id, chat_id: chat_id})

  @impl true
  def ticket_queue_release(claim_token, reason),
    do: ticket_queue_post("release", %{claim_token: claim_token, reason: reason})

  @impl true
  def ticket_queue_chats_to_clear, do: ticket_queue_post("chats-to-clear", %{})

  @impl true
  def ticket_queue_chat_cleared(entry_id, chat_id, outcome),
    do:
      ticket_queue_post("chat-cleared", %{entry_id: entry_id, chat_id: chat_id, outcome: outcome})

  defp ticket_queue_post(action, body) do
    config = RuntimeConfig.ai_service!()

    case Transport.post(
           "#{config.base_url}/internal/v1/ticket-queue/#{action}",
           headers: [{"x-internal-token", RuntimeConfig.internal_job_token!()}],
           json: body,
           receive_timeout: config.health_timeout_ms,
           retry: false
         ) do
      {:ok, %{status: status, body: body}} when status in 200..299 -> {:ok, body}
      {:ok, %{status: status, body: body}} -> {:error, {:ai_service_error, status, body}}
      {:error, reason} -> {:error, {:request_failed, reason}}
    end
  end

  @impl true
  def ticket_queue_status(owner) do
    config = RuntimeConfig.ai_service!()

    case Transport.get(
           "#{config.base_url}/internal/v1/ticket-queue",
           headers: [{"x-internal-token", RuntimeConfig.internal_job_token!()}],
           params: [owner: owner],
           receive_timeout: config.run_timeout_ms,
           retry: false
         ) do
      {:ok, %{status: status, body: body}} when status in 200..299 -> {:ok, body}
      {:ok, %{status: status, body: body}} -> {:error, {:ai_service_error, status, body}}
      {:error, reason} -> {:error, {:request_failed, reason}}
    end
  end

  @ticket_queue_paths %{
    "config" => "config",
    "enqueue" => "enqueue",
    "retry" => "entries/retry",
    "cancel" => "entries/cancel",
    "complete" => "entries/complete"
  }

  @impl true
  def ticket_queue_command(owner, command, body) when is_map_key(@ticket_queue_paths, command) do
    config = RuntimeConfig.ai_service!()

    # One bounded attempt: a change to the owner's queue is never sent twice. An enqueue without a request drafts
    # the plan with a model turn, so this waits as long as a run may.
    case Transport.post(
           "#{config.base_url}/internal/v1/ticket-queue/#{Map.fetch!(@ticket_queue_paths, command)}",
           headers: [{"x-internal-token", RuntimeConfig.internal_job_token!()}],
           json: Map.put(body, "owner", owner),
           receive_timeout: config.run_timeout_ms,
           retry: false
         ) do
      {:ok, %{status: status, body: body}} when status in 200..299 -> {:ok, body}
      {:ok, %{status: status, body: body}} -> {:error, {:ai_service_error, status, body}}
      {:error, reason} -> {:error, {:request_failed, reason}}
    end
  end

  @impl true
  def assets_overview(owner, filters), do: work_overview("assets", owner, filters)

  @impl true
  def run_graph, do: run_graph_get("/internal/v1/run-graph", [])

  @impl true
  def run_graph_traces(owner, filters),
    do:
      run_graph_get(
        "/internal/v1/run-graph/traces",
        Map.to_list(Map.put(filters, "owner", owner))
      )

  defp run_graph_get(path, params) do
    config = RuntimeConfig.ai_service!()

    case Transport.get(
           "#{config.base_url}#{path}",
           headers: [{"x-internal-token", RuntimeConfig.internal_job_token!()}],
           params: params,
           receive_timeout: config.health_timeout_ms,
           retry: false
         ) do
      {:ok, %{status: status, body: body}} when status in 200..299 -> {:ok, body}
      {:ok, %{status: status, body: body}} -> {:error, {:ai_service_error, status, body}}
      {:error, reason} -> {:error, {:request_failed, reason}}
    end
  end

  @impl true
  def ticket_work_plan(owner, key) do
    config = RuntimeConfig.ai_service!()

    case Transport.get(
           "#{config.base_url}/internal/v1/tickets/#{URI.encode_www_form(key)}/work-plan",
           headers: [{"x-internal-token", RuntimeConfig.internal_job_token!()}],
           params: [owner: owner],
           receive_timeout: config.run_timeout_ms,
           retry: false
         ) do
      {:ok, %{status: status, body: body}} when status in 200..299 -> {:ok, body}
      {:ok, %{status: status, body: body}} -> {:error, {:ai_service_error, status, body}}
      {:error, reason} -> {:error, {:request_failed, reason}}
    end
  end

  defp work_overview(kind, owner, filters) do
    config = RuntimeConfig.ai_service!()

    case Transport.get(
           "#{config.base_url}/internal/v1/#{kind}/overview",
           headers: [{"x-internal-token", RuntimeConfig.internal_job_token!()}],
           params: Map.to_list(Map.put(filters, "owner", owner)),
           receive_timeout: config.run_timeout_ms,
           retry: false
         ) do
      {:ok, %{status: status, body: body}} when status in 200..299 -> {:ok, body}
      {:ok, %{status: status, body: body}} -> {:error, {:ai_service_error, status, body}}
      {:error, reason} -> {:error, {:request_failed, reason}}
    end
  end

  @impl true
  def proxmox_propose(owner, proposal) do
    config = RuntimeConfig.ai_service!()

    # Proposing only reads the guest and records a pending approval, so one
    # bounded attempt is enough; nothing is retried.
    case Transport.post(
           "#{config.base_url}/internal/v1/proxmox/actions/propose",
           headers: [{"x-internal-token", RuntimeConfig.internal_job_token!()}],
           json: Map.put(proposal, :owner, owner),
           receive_timeout: config.run_timeout_ms,
           retry: false
         ) do
      {:ok, %{status: status, body: body}} when status in 200..299 -> {:ok, body}
      {:ok, %{status: status, body: body}} -> {:error, {:ai_service_error, status, body}}
      {:error, reason} -> {:error, {:request_failed, reason}}
    end
  end

  # ------------------------------------------------------------
  # Health
  # ------------------------------------------------------------

  @impl true
  def health do
    config =
      RuntimeConfig.ai_service!()

    case Transport.get(
           "#{config.base_url}/health",
           receive_timeout: config.health_timeout_ms,
           retry: false
         ) do
      {:ok, %{status: status, body: body}}
      when status in 200..299 ->
        {:ok, body}

      {:ok, %{status: status, body: body}} ->
        {:error,
         {
           :ai_service_error,
           status,
           body
         }}

      {:error, reason} ->
        {:error,
         {
           :request_failed,
           reason
         }}
    end
  end

  # ------------------------------------------------------------
  # Readiness
  # ------------------------------------------------------------

  @impl true
  def ready do
    config =
      RuntimeConfig.ai_service!()

    case Transport.get(
           "#{config.base_url}/ready",
           receive_timeout: config.ready_timeout_ms,
           retry: false
         ) do
      {:ok, %{status: status, body: body}}
      when status in 200..299 ->
        {:ok, body}

      {:ok, %{status: status, body: body}} ->
        {:error,
         {
           :ai_service_error,
           status,
           body
         }}

      {:error, reason} ->
        {:error,
         {
           :request_failed,
           reason
         }}
    end
  end
end
