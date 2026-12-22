defmodule ItsmBackendWeb.Router do
  use ItsmBackendWeb, :router

  pipeline :api do
    plug :accepts, ["json"]
    plug ItsmBackendWeb.ClientAddress
    plug :api_response_headers
  end

  # Internal routes are for the local AI runtime; a peer outside the
  # configured networks gets a 404 before authentication is even read.
  pipeline :internal do
    plug ItsmBackendWeb.InternalOnly
  end

  # JSON from this API is private to the signed-in browser: never cached, never
  # content-sniffed, never framed, and never downgraded to plain HTTP once a
  # browser has seen it over the tailnet.
  defp api_response_headers(conn, _opts) do
    conn
    |> put_secure_browser_headers(%{
      "x-frame-options" => "DENY",
      "referrer-policy" => "no-referrer",
      "permissions-policy" =>
        "camera=(), microphone=(), geolocation=(), payment=(), usb=(), serial=(), bluetooth=()",
      "cross-origin-opener-policy" => "same-origin",
      "strict-transport-security" => "max-age=31536000"
    })
    |> put_resp_header("cache-control", "no-store")
  end

  scope "/api",
        ItsmBackendWeb do
    pipe_through :api

    get "/health",
        HealthController,
        :index

    # Application authentication / identity.
    post "/v1/auth/register", AuthController, :register
    post "/v1/auth/verify-email", AuthController, :verify_email
    post "/v1/auth/resend-verification", AuthController, :resend_verification
    get "/v1/auth/verification", AuthController, :verification_status
    post "/v1/auth/login", AuthController, :login
    get "/v1/auth/me", AuthController, :me
    get "/v1/submission-intents", SubmissionIntentController, :show
    post "/v1/submission-intents", SubmissionIntentController, :reserve
    post "/v1/submission-intents/acknowledge", SubmissionIntentController, :acknowledge
    get "/v1/extensions", ExtensionController, :index
    post "/v1/extensions", ExtensionController, :command
    get "/v1/extensions/records", ExtensionRecordController, :index
    post "/v1/extensions/records", ExtensionRecordController, :create
    get "/v1/extensions/records/:id", ExtensionRecordController, :show
    get "/v1/extensions/records/:id/events", ExtensionRecordController, :events
    post "/v1/extensions/records/:id/review", ExtensionRecordController, :review
    post "/v1/extensions/records/:id/activate", ExtensionRecordController, :activate
    post "/v1/extensions/records/:id/revoke", ExtensionRecordController, :revoke
    post "/v1/extensions/records/:id/disable", ExtensionRecordController, :disable
    post "/v1/extensions/records/:id/enable", ExtensionRecordController, :enable
    get "/v1/integrations", IntegrationController, :index
    get "/v1/proxmox/overview", ProxmoxController, :overview
    get "/v1/proxmox/health", ProxmoxController, :health
    get "/v1/tailnet/overview", TailnetController, :overview
    get "/v1/automation", AutomationController, :board
    post "/v1/automation/pause", AutomationController, :pause
    post "/v1/automation/resume", AutomationController, :resume
    post "/v1/automation/undo", AutomationController, :undo
    get "/v1/ticket-queue", TicketQueueController, :status
    post "/v1/ticket-queue/config", TicketQueueController, :config
    post "/v1/ticket-queue/enqueue", TicketQueueController, :enqueue
    post "/v1/ticket-queue/entries/retry", TicketQueueController, :retry
    post "/v1/ticket-queue/entries/cancel", TicketQueueController, :cancel
    post "/v1/ticket-queue/entries/complete", TicketQueueController, :complete
    get "/v1/tickets/overview", WorkOverviewController, :tickets
    get "/v1/assets/overview", WorkOverviewController, :assets
    get "/v1/tickets/:key/work-plan", WorkOverviewController, :work_plan
    get "/v1/run-graph", RunGraphController, :graph
    get "/v1/run-graph/traces", RunGraphController, :traces
    get "/v1/proxmox/actions", ProxmoxActionController, :index
    post "/v1/proxmox/actions", ProxmoxActionController, :create
    post "/v1/proxmox/actions/:id/approve", ProxmoxActionController, :approve
    post "/v1/proxmox/actions/:id/reject", ProxmoxActionController, :reject
    get "/v1/learning", LearningController, :index
    post "/v1/learning/preflight", LearningController, :preflight
    get "/v1/learning/runs", LearningController, :runs
    get "/v1/learning/runs/resolve", LearningController, :resolve_run
    post "/v1/learning/runs", LearningController, :start_run
    post "/v1/learning/runs/:id/cancel", LearningController, :cancel_run
    get "/v1/learning/corrections", LearningController, :corrections
    post "/v1/learning/corrections", LearningController, :save_corrections
    get "/v1/workflows", WorkflowController, :index
    post "/v1/workflows", WorkflowController, :create
    get "/v1/workflows/:id", WorkflowController, :show
    put "/v1/workflows/:id", WorkflowController, :update
    delete "/v1/workflows/:id", WorkflowController, :delete
    post "/v1/workflows/:id/runs", WorkflowController, :run
    get "/v1/workflows/:id/runs", WorkflowController, :runs
    get "/v1/topologies", TopologyController, :index
    post "/v1/topologies", TopologyController, :create
    get "/v1/topologies/:id", TopologyController, :show
    put "/v1/topologies/:id", TopologyController, :update
    delete "/v1/topologies/:id", TopologyController, :delete
    post "/v1/topologies/:id/drift", TopologyController, :drift
    post "/v1/engineering/netlist", EngineeringController, :netlist
    post "/v1/auth/logout", AuthController, :logout
    post "/v1/auth/forgot-password", AuthController, :forgot_password
    post "/v1/auth/reset-password", AuthController, :reset_password
    get "/v1/auth/sessions", SessionController, :index
    post "/v1/auth/sessions/revoke-others", SessionController, :revoke_others
    post "/v1/auth/sessions/:id/revoke", SessionController, :revoke
    get "/v1/auth/preferences", PreferenceController, :show
    put "/v1/auth/preferences", PreferenceController, :update

    # Durable user-owned chat threads.
    post "/v1/chats", ChatController, :create
    get "/v1/chats", ChatController, :index
    # Before /v1/chats/:id, so "search" is never read as a chat id.
    get "/v1/chats/search", ChatController, :search
    get "/v1/chats/:id", ChatController, :show
    patch "/v1/chats/:id", ChatController, :update
    get "/v1/chats/:id/history", ChatController, :history
    delete "/v1/chats/:id", ChatController, :delete

    post "/v1/agent/run",
         AgentController,
         :run

    post "/v1/jobs",
         JobController,
         :create

    get "/v1/jobs/:id",
        JobController,
        :show

    post "/v1/jobs/:id/approve",
         JobController,
         :approve

    post "/v1/jobs/:id/reject", JobController, :reject

    post "/v1/jobs/:id/feedback", JobFeedbackController, :create
    get "/v1/feedback", JobFeedbackController, :index
    get "/v1/feedback/review", FeedbackReviewController, :index
    post "/v1/feedback/:id/review", FeedbackReviewController, :review

    get "/v1/operations", OperationsController, :index

    get "/v2/chats/:id/history", ChatController, :history
    get "/v2/jobs/:id", JobController, :show
    post "/v2/jobs/socket-token", SocketTokenController, :create
    post "/v2/jobs/:id/approve", JobController, :approve
    post "/v2/jobs/:id/reject", JobController, :reject
    post "/v2/jobs/:id/cancel", JobController, :cancel

    # One-time hand-over of an approved request's temporary password to its owner.
    post "/v2/jobs/:job_id/credentials/:credential_id/reveal",
         CredentialHandoverController,
         :reveal

    # ----------------------------------------------------------
    # Internal AI -> Phoenix durable-job protocol
    #
    # Mounted under a nested scope so every route passes the
    # loopback/network guard before its controller reads the token.
    # ----------------------------------------------------------

    scope "/internal" do
      pipe_through :internal

      # Internal trusted account provisioning -> encrypted SurrealDB storage.
      post "/v1/provisioned-accounts",
           ProvisionedAccountController,
           :create

      post "/v1/provisioned-mailboxes", ProvisionedMailboxController, :create

      # Approved AI notification -> durable mail outbox (queued, not delivered).
      post "/v1/notifications", UserNotificationController, :create

      # Approved password reset -> encrypted temporary credential.
      post "/v1/directory-credentials", DirectoryCredentialController, :create

      post "/v1/jobs/:id/heartbeat",
           JobHeartbeatController,
           :heartbeat

      post "/v1/jobs/:id/metrics", JobMetricController, :create

      post "/v1/jobs/:id/completion",
           JobCompletionController,
           :complete
    end
  end

  if Application.compile_env(:itsm_backend, :dev_routes, false) do
    scope "/dev" do
      forward "/mailbox", Plug.Swoosh.MailboxPreview
    end
  end
end
