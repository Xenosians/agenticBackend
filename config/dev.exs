import Config

# ------------------------------------------------------------
# Phoenix endpoint
# ------------------------------------------------------------

# The development server is still reachable from the tailnet through
# `tailscale serve`, so it uses the same secret policy as production: the
# value comes from the environment and is never committed. The launcher
# (tmp/live-acceptance/start_stack.py) loads it from .env.
secret_key_base =
  System.get_env("SECRET_KEY_BASE") ||
    raise """
    environment variable SECRET_KEY_BASE is missing.
    Generate one with: mix phx.gen.secret
    """

config :itsm_backend, ItsmBackendWeb.Endpoint,
  url: [
    scheme: "http",
    host: "localhost",
    port: 4000
  ],
  http: [
    ip: {127, 0, 0, 1},
    port: 4000
  ],
  check_origin: false,
  # A long-running lab server without a file watcher sets
  # PHX_CODE_RELOADER=false: the reloader rescans the source tree on every
  # request, which is slow on a mounted Windows drive.
  code_reloader: System.get_env("PHX_CODE_RELOADER", "true") != "false",
  debug_errors: false,
  secret_key_base: secret_key_base,
  watchers: []

# ------------------------------------------------------------
# Development browser frontend
# ------------------------------------------------------------

config :itsm_backend,
       :cors,
       allowed_origins: [
         "http://localhost:8080",
         "http://127.0.0.1:8080"
       ]

# ------------------------------------------------------------
# Development AI service
# ------------------------------------------------------------

config :itsm_backend,
       :ai_service,
       base_url: "http://127.0.0.1:8000",
       run_timeout_ms: 300_000,
       execute_timeout_ms: 10_000,
       health_timeout_ms: 5_000,
       ready_timeout_ms: 5_000

# ------------------------------------------------------------
# Development durable queue worker
# ------------------------------------------------------------

config :itsm_backend,
       :queue_worker,
       enabled: true,
       poll_interval_ms: 1_000,
       lease_seconds: 300

# ------------------------------------------------------------
# Development runtime
#
# The Swoosh mailbox preview renders every message the local
# mailer accepted. Development is reachable from the tailnet,
# so it stays off unless explicitly requested for one session.
# ------------------------------------------------------------

config :itsm_backend,
  dev_routes: System.get_env("DEV_ROUTES") == "true"

config :logger,
       :default_formatter,
       format: "[$level] $message\n"

# Request parameters (including sign-in credentials) are not logged.
config :logger, level: :info

config :phoenix,
       :stacktrace_depth,
       20

config :phoenix,
       :plug_init_mode,
       :runtime

config :swoosh,
       :api_client,
       Swoosh.ApiClient.Req
