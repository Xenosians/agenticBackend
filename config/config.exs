import Config

# ------------------------------------------------------------
# Application
# ------------------------------------------------------------

config :itsm_backend,
  generators: [
    timestamp_type: :utc_datetime
  ],
  ai_client: ItsmBackend.AIClient.HTTP

# ------------------------------------------------------------
# Phoenix endpoint
#
# Environment-specific endpoint identity belongs in dev/test
# configuration or runtime production configuration.
# ------------------------------------------------------------

config :itsm_backend, ItsmBackendWeb.Endpoint,
  adapter: Bandit.PhoenixAdapter,
  render_errors: [
    formats: [
      json: ItsmBackendWeb.ErrorJSON
    ],
    layout: false
  ],
  pubsub_server: ItsmBackend.PubSub,
  live_view: [
    signing_salt: "Iqpmeovp"
  ]

# ------------------------------------------------------------
# Mailer
# ------------------------------------------------------------

config :itsm_backend,
       ItsmBackend.Mailer,
       adapter: Swoosh.Adapters.Local

config :swoosh,
       :api_client,
       Swoosh.ApiClient.Req

# ------------------------------------------------------------
# Logger
# ------------------------------------------------------------

config :logger,
       :default_formatter,
       format: "$time $metadata[$level] $message\n",
       metadata: [
         :request_id
       ]

# Even if a future logger level is lowered, request parameters redact these
# fields before they reach a log line.
config :phoenix,
       :filter_parameters,
       ["password", "new_password", "token", "csrf_token", "authorization"]

# ------------------------------------------------------------
# JSON
# ------------------------------------------------------------

config :phoenix,
       :json_library,
       Jason

config :phoenix,
       :filter_parameters,
       [
         "api_key",
         "base64",
         "text",
         "password",
         "new_password",
         "temporary_password",
         "token",
         "session_token"
       ]

# Environment-specific configuration must remain last.
import_config "#{config_env()}.exs"
