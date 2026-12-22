defmodule ItsmBackend.AIClient do
  @moduledoc """
  Behaviour and compatibility boundary for Phoenix -> AI calls.

  Durable job execution has three protocol shapes:

    * execute_job/4 for legacy/no-context callers
    * execute_job/5 for bounded conversation context
    * execute_job/6 for a persisted requested workflow binding

  Queue workers should call dispatch_job/7 instead of probing callback
  availability themselves.  This keeps compatibility policy centralized and
  refuses to silently drop non-empty context when a client lacks execute_job/5.
  """

  @callback run(
              user_id :: String.t(),
              message :: String.t()
            ) ::
              {:ok, map()}
              | {:error, term()}

  @callback execute_job(
              job_id :: String.t(),
              attempt :: pos_integer(),
              user_id :: String.t(),
              message :: String.t()
            ) ::
              {:ok, map()}
              | {:error, term()}

  @callback execute_job(
              job_id :: String.t(),
              attempt :: pos_integer(),
              user_id :: String.t(),
              message :: String.t(),
              context :: list()
            ) ::
              {:ok, map()}
              | {:error, term()}

  @callback execute_job(String.t(), pos_integer(), String.t(), String.t(), list(), map() | nil) ::
              {:ok, map()} | {:error, term()}

  @optional_callbacks execute_job: 5, execute_job: 6

  @spec dispatch_job(
          module(),
          String.t(),
          pos_integer(),
          String.t(),
          String.t(),
          list(),
          map() | nil
        ) ::
          {:ok, map()} | {:error, term()}
  def dispatch_job(client, job_id, attempt, user_id, message, context, nil) do
    dispatch_job(client, job_id, attempt, user_id, message, context)
  end

  def dispatch_job(client, job_id, attempt, user_id, message, context, workflow_binding) do
    with {:ok, _} <-
           ItsmBackend.AIClient.JobContract.build_execute_request(
             job_id,
             attempt,
             user_id,
             message,
             context,
             workflow_binding
           ) do
      if function_exported?(client, :execute_job, 6),
        do: client.execute_job(job_id, attempt, user_id, message, context, workflow_binding),
        else: {:error, {:ai_client_missing_workflow_callback, client}}
    end
  end

  @callback approve(approval_id :: String.t(), confirm_name :: String.t() | nil) ::
              {:ok, map()}
              | {:error, term()}

  @callback reject(approval_id :: String.t()) ::
              {:ok, map()}
              | {:error, term()}

  # Reads the durable outcome of an approval the AI already decided (never decides,
  # claims or runs anything): how an action recorded `outcome_unknown` because a long
  # change outlived the approval call is settled later (1 December 2026).
  @callback approval_outcome(approval_id :: String.t()) ::
              {:ok, map()}
              | {:error, term()}

  @optional_callbacks approval_outcome: 1

  @callback health() ::
              {:ok, map()}
              | {:error, term()}

  @callback ready() ::
              {:ok, map()}
              | {:error, term()}

  @callback integrations() ::
              {:ok, map()}
              | {:error, term()}

  # Each dashboard read names the signed-in account (`owner`, from the session):
  # the AI reads that account's own Proxmox or Tailscale link, else the
  # machine default (owner decision, 17 November).
  @callback proxmox_overview(owner :: String.t()) ::
              {:ok, map()}
              | {:error, term()}

  # Reads each guest's newest backup and every node's physical disk health; changes nothing.
  @callback proxmox_health(owner :: String.t()) ::
              {:ok, map()}
              | {:error, term()}

  # Reads each tailnet device's health and the tailnet's DNS settings; changes nothing.
  @callback tailnet_overview(owner :: String.t()) ::
              {:ok, map()}
              | {:error, term()}

  # The signed-in account's Jira ticket queue and the IT asset inventory
  # (owner decisions, 4 December 2026); bounded filters only, changes nothing.
  @callback tickets_overview(owner :: String.t(), filters :: map()) ::
              {:ok, map()}
              | {:error, term()}

  @callback assets_overview(owner :: String.t(), filters :: map()) ::
              {:ok, map()}
              | {:error, term()}

  # Reads one ticket and its comments and drafts a one-line plan plus the
  # request "Do it" would send (owner decision, 4 December 2026); the key is
  # already a checked Jira key. Changes nothing.
  @callback ticket_work_plan(owner :: String.t(), key :: String.t()) ::
              {:ok, map()}
              | {:error, term()}

  # The run graph (owner, 22 Dec 2026): the static pipeline graph, and the
  # signed-in account's own traces of what each step did (names, counts,
  # durations, statuses; never request text). Read-only.
  @callback run_graph() :: {:ok, map()} | {:error, term()}
  @callback run_graph_traces(owner :: String.t(), filters :: map()) ::
              {:ok, map()} | {:error, term()}

  # Asks the AI to prepare one governed guest action for the authenticated
  # owner; it returns a pending approval, never a result. The proposal names
  # the exact guest (or none, for a guest the change creates) and the change's
  # own values.
  @callback proxmox_propose(
              owner :: String.t(),
              proposal :: map()
            ) ::
              {:ok, map()}
              | {:error, term()}

  # Asks the AI to stop one running attempt. Phoenix has already recorded the
  # cancel, so a failed request never undoes it; the attempt's lease ends.
  @callback cancel_job(job_id :: String.t(), attempt :: pos_integer()) ::
              {:ok, map()}
              | {:error, term()}

  # The owner's Automation board (FR-141): what Janus did on its own, what it
  # runs next and the latest result of each kind of work. The AI answers only
  # for the account its owner automation belongs to; it changes nothing.
  @callback automation_board(owner :: String.t()) ::
              {:ok, map()}
              | {:error, term()}

  # Pauses or resumes every automatic action, or undoes one action that has an
  # undo, for the automation's own owner only. `command` is "pause", "resume"
  # or "undo"; `body` holds only that command's checked fields.
  @callback automation_command(owner :: String.t(), command :: String.t(), body :: map()) ::
              {:ok, map()}
              | {:error, term()}

  # Asks the AI whether a reviewed workflow definition can run, with the same admission every run of it
  # passes (owner decision 8 Dec 2026: offer only chains Janus can run). It reads the specialists
  # registered now and changes nothing. `{:ok, %{"runnable" => true}}` or a refusal with a fixed code.
  @callback check_workflow(definition :: map()) ::
              {:ok, map()}
              | {:error, term()}

  # The owner's ticket auto-work queue (owner, 15 Dec 2026). The AI owns the queue; Phoenix leases the next due
  # entry (`%{"claim" => nil}` while the queue is off, paused or empty), binds the durable job it created for
  # that claim, or releases a claim it could not turn into a job. Internal token only; nothing is public.
  @callback ticket_queue_claim() :: {:ok, map()} | {:error, term()}
  @callback ticket_queue_bind(
              claim_token :: String.t(),
              job_id :: String.t(),
              chat_id :: String.t()
            ) ::
              {:ok, map()} | {:error, term()}
  @callback ticket_queue_release(claim_token :: String.t(), reason :: String.t()) ::
              {:ok, map()} | {:error, term()}

  # Owner, 21 Dec 2026: "if janus succeed then clear the chat on auto ticketing ... and also the jira ticket". The
  # AI lists the auto-work chats of tickets Janus finished entirely on its own; Phoenix archives each one and
  # reports `cleared`, `gone` or `refused` once. Internal token only.
  @callback ticket_queue_chats_to_clear() :: {:ok, map()} | {:error, term()}
  @callback ticket_queue_chat_cleared(
              entry_id :: String.t(),
              chat_id :: String.t(),
              outcome :: String.t()
            ) :: {:ok, map()} | {:error, term()}

  # The owner's Auto-work panel: the queue's state and entries, and one change (`command` is "config",
  # "enqueue", "retry", "cancel" or "complete"; `body` holds only that command's checked fields). The AI answers
  # only for the machine owner.
  @callback ticket_queue_status(owner :: String.t()) :: {:ok, map()} | {:error, term()}
  @callback ticket_queue_command(owner :: String.t(), command :: String.t(), body :: map()) ::
              {:ok, map()} | {:error, term()}

  @optional_callbacks cancel_job: 2,
                      automation_board: 1,
                      automation_command: 3,
                      check_workflow: 1,
                      ticket_queue_claim: 0,
                      ticket_queue_bind: 3,
                      ticket_queue_release: 2,
                      ticket_queue_chats_to_clear: 0,
                      ticket_queue_chat_cleared: 3,
                      ticket_queue_status: 1,
                      ticket_queue_command: 3,
                      proxmox_overview: 1,
                      proxmox_health: 1,
                      proxmox_propose: 2,
                      tailnet_overview: 1,
                      tickets_overview: 2,
                      assets_overview: 2,
                      ticket_work_plan: 2,
                      run_graph: 0,
                      run_graph_traces: 2

  @doc "Asks the AI to stop a cancelled attempt, when the client supports it."
  @spec stop_job(module(), String.t(), pos_integer()) :: {:ok, map()} | {:error, term()}
  def stop_job(client, job_id, attempt) do
    if function_exported?(client, :cancel_job, 2),
      do: client.cancel_job(job_id, attempt),
      else: {:error, {:ai_client_missing_cancel_callback, client}}
  end

  @spec dispatch_job(
          module(),
          String.t(),
          pos_integer(),
          String.t(),
          String.t(),
          list()
        ) ::
          {:ok, map()}
          | {:error, term()}
  def dispatch_job(
        client,
        job_id,
        attempt,
        user_id,
        message,
        context
      )
      when is_atom(client) and
             is_binary(job_id) and
             is_integer(attempt) and
             attempt > 0 and
             is_binary(user_id) and
             is_binary(message) and
             is_list(context) do
    cond do
      function_exported?(
        client,
        :execute_job,
        5
      ) ->
        client.execute_job(
          job_id,
          attempt,
          user_id,
          message,
          context
        )

      context == [] and
          function_exported?(
            client,
            :execute_job,
            4
          ) ->
        client.execute_job(
          job_id,
          attempt,
          user_id,
          message
        )

      true ->
        {:error,
         {
           :ai_client_missing_context_callback,
           client
         }}
    end
  end

  def dispatch_job(
        client,
        job_id,
        attempt,
        user_id,
        message,
        context
      ) do
    {:error,
     {
       :invalid_ai_dispatch,
       client,
       job_id,
       attempt,
       user_id,
       message,
       context
     }}
  end
end
