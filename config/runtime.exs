import Config

# ------------------------------------------------------------
# Runtime environment helpers
# ------------------------------------------------------------

required_env = fn variable ->
  case System.get_env(variable) do
    nil ->
      raise """
      environment variable #{variable} is missing.
      """

    value ->
      if String.trim(value) == "" do
        raise """
        environment variable #{variable} must not be blank.
        """
      end

      value
  end
end

parse_positive_integer_env = fn variable, value ->
  normalized =
    String.trim(value)

  case Integer.parse(normalized) do
    {integer, ""}
    when integer > 0 ->
      integer

    _ ->
      raise """
      environment variable #{variable} must be a positive integer.
      """
  end
end

parse_public_url = fn variable, value ->
  normalized =
    String.trim(value)

  uri =
    URI.parse(normalized)

  valid_path? =
    uri.path in [
      nil,
      "",
      "/"
    ]

  if uri.scheme in [
       "http",
       "https"
     ] and
       is_binary(uri.host) and
       uri.host != "" and
       is_integer(uri.port) and
       uri.port > 0 and
       is_nil(uri.userinfo) and
       is_nil(uri.query) and
       is_nil(uri.fragment) and
       valid_path? do
    %{
      scheme: uri.scheme,
      host: uri.host,
      port: uri.port
    }
  else
    raise """
    environment variable #{variable} must be an HTTP(S) origin containing a valid host and port and no path, query, fragment, or credentials.
    """
  end
end

parse_bind_ip = fn variable, value ->
  normalized =
    value
    |> String.trim()
    |> String.to_charlist()

  case :inet.parse_address(normalized) do
    {:ok, address} ->
      address

    {:error, _reason} ->
      raise """
      environment variable #{variable} must be a valid IPv4 or IPv6 address.
      """
  end
end

# Request parameters can contain credentials. The development endpoint echoes
# controller parameters at debug level, so non-test environments run at info.
if config_env() != :test do
  config :logger, level: :info
end

# ------------------------------------------------------------
# Phoenix server
# ------------------------------------------------------------

if System.get_env("PHX_SERVER") do
  config :itsm_backend,
         ItsmBackendWeb.Endpoint,
         server: true
end

# Non-production environments own explicit endpoint defaults in
# dev.exs/test.exs and may override the listening port.
if config_env() != :prod do
  case System.get_env("PORT") do
    nil ->
      :ok

    value ->
      port =
        parse_positive_integer_env.(
          "PORT",
          value
        )

      config :itsm_backend,
             ItsmBackendWeb.Endpoint,
             http: [
               port: port
             ]
  end
end

# ------------------------------------------------------------
# AI service
# ------------------------------------------------------------

if config_env() == :prod do
  config :itsm_backend,
         :ai_service,
         base_url: required_env.("AI_SERVICE_URL"),
         run_timeout_ms: required_env.("AI_RUN_TIMEOUT_MS"),
         execute_timeout_ms: required_env.("AI_EXECUTE_TIMEOUT_MS"),
         health_timeout_ms: required_env.("AI_HEALTH_TIMEOUT_MS"),
         ready_timeout_ms: required_env.("AI_READY_TIMEOUT_MS")
else
  ai_service_overrides =
    [
      base_url: System.get_env("AI_SERVICE_URL"),
      run_timeout_ms: System.get_env("AI_RUN_TIMEOUT_MS"),
      execute_timeout_ms: System.get_env("AI_EXECUTE_TIMEOUT_MS"),
      health_timeout_ms: System.get_env("AI_HEALTH_TIMEOUT_MS"),
      ready_timeout_ms: System.get_env("AI_READY_TIMEOUT_MS")
    ]
    |> Enum.reject(fn {_key, value} ->
      is_nil(value)
    end)

  if ai_service_overrides != [] do
    config :itsm_backend,
           :ai_service,
           ai_service_overrides
  end
end

# ------------------------------------------------------------
# Durable queue worker
#
# QUEUE_WORKER_MAX_PARALLEL_JOBS is optional (1 or 2). Without it the
# worker keeps one job in flight; with 2, a second chat runs while the
# first one works. One chat's turns always run in order.
# ------------------------------------------------------------

queue_worker_parallel_jobs =
  case System.get_env("QUEUE_WORKER_MAX_PARALLEL_JOBS") do
    nil -> []
    value -> [max_parallel_jobs: value]
  end

if config_env() == :prod do
  config :itsm_backend,
         :queue_worker,
         [
           enabled: required_env.("QUEUE_WORKER_ENABLED"),
           poll_interval_ms: required_env.("QUEUE_WORKER_POLL_INTERVAL_MS"),
           lease_seconds: required_env.("QUEUE_WORKER_LEASE_SECONDS")
         ] ++ queue_worker_parallel_jobs
else
  queue_worker_overrides =
    [
      enabled: System.get_env("QUEUE_WORKER_ENABLED"),
      poll_interval_ms: System.get_env("QUEUE_WORKER_POLL_INTERVAL_MS"),
      lease_seconds: System.get_env("QUEUE_WORKER_LEASE_SECONDS")
    ]
    |> Enum.reject(fn {_key, value} ->
      is_nil(value)
    end)
    |> Kernel.++(queue_worker_parallel_jobs)

  if queue_worker_overrides != [] do
    config :itsm_backend,
           :queue_worker,
           queue_worker_overrides
  end
end

# ------------------------------------------------------------
# Ticket auto-work dispatcher
# ------------------------------------------------------------

# Ticket auto-work (owner, 15 Dec 2026): Phoenix asks the AI's ticket queue for
# one due ticket per poll and creates its durable job. Off unless enabled; the
# queue itself stays off until its owner turns auto-work on.
ticket_queue_dispatcher_enabled =
  System.get_env("TICKET_QUEUE_DISPATCHER_ENABLED") ||
    if(config_env() == :dev, do: "true", else: "false")

config :itsm_backend,
       :ticket_queue_dispatcher,
       enabled: ticket_queue_dispatcher_enabled,
       poll_interval_ms: System.get_env("TICKET_QUEUE_DISPATCHER_POLL_MS") || "15000"

# ------------------------------------------------------------
# Task-completion mail lifecycle
# ------------------------------------------------------------

config :itsm_backend,
       :task_completion_mail,
       enabled: System.get_env("TASK_COMPLETION_MAIL_ENABLED") || "true"

# ------------------------------------------------------------
# Internal service authentication
# ------------------------------------------------------------

internal_job_token =
  System.get_env("ITSM_INTERNAL_JOB_TOKEN")

normalized_internal_job_token =
  case internal_job_token do
    nil ->
      nil

    token ->
      String.trim(token)
  end

case {
  config_env(),
  normalized_internal_job_token
} do
  {:prod, nil} ->
    raise """
    environment variable ITSM_INTERNAL_JOB_TOKEN is missing.
    """

  {:prod, ""} ->
    raise """
    environment variable ITSM_INTERNAL_JOB_TOKEN must not be blank.
    """

  {_environment, nil} ->
    :ok

  {_environment, ""} ->
    :ok

  {_environment, token} ->
    config :itsm_backend,
           :internal_job_token,
           token
end

# ------------------------------------------------------------
# Browser frontend origins
# ------------------------------------------------------------

cors_allowed_origins =
  System.get_env("CORS_ALLOWED_ORIGINS")

case {
  config_env(),
  cors_allowed_origins
} do
  {:prod, nil} ->
    raise """
    environment variable CORS_ALLOWED_ORIGINS is missing.
    """

  {_environment, nil} ->
    :ok

  {_environment, value} ->
    origins =
      value
      |> String.split(
        ",",
        trim: true
      )
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

    if origins == [] do
      raise """
      environment variable CORS_ALLOWED_ORIGINS must contain at least one origin.
      """
    end

    config :itsm_backend,
           :cors,
           allowed_origins: origins
end

# ------------------------------------------------------------
# HTTP Host allowlist
#
# A request whose Host header is not listed never reaches the
# router. Empty means "not enforced" (test and embedded use);
# production derives the list from PHX_PUBLIC_URL when the
# operator does not supply ALLOWED_HOSTS.
# ------------------------------------------------------------

allowed_hosts =
  (System.get_env("ALLOWED_HOSTS") || "")
  |> String.split(",", trim: true)
  |> Enum.map(&String.trim/1)
  |> Enum.reject(&(&1 == ""))

# Tests always run with the guard disabled, even when a deployment .env was
# sourced for the SurrealDB settings; the guard's own tests set an allowlist
# explicitly.
if config_env() != :test and allowed_hosts != [] do
  config :itsm_backend, :allowed_hosts, allowed_hosts
end

# ------------------------------------------------------------
# Internal AI -> Phoenix routes
#
# These routes carry a shared token and must not be reachable
# through a public reverse proxy. The default is loopback only;
# a multi-host deployment names its own networks explicitly.
# ------------------------------------------------------------

config :itsm_backend,
       :internal_allowed_cidrs,
       (System.get_env("INTERNAL_ALLOWED_CIDRS") || "127.0.0.0/8,::1/128")
       |> String.split(",", trim: true)
       |> Enum.map(&String.trim/1)
       |> Enum.reject(&(&1 == ""))

# ------------------------------------------------------------
# SurrealDB
# ------------------------------------------------------------

surreal_database = required_env.("SURREALDB_DATABASE") |> String.trim()

surreal_database =
  if config_env() == :test do
    test_database =
      System.get_env("SURREALDB_TEST_DATABASE", surreal_database <> "_test") |> String.trim()

    if String.trim(test_database) == "" or test_database == surreal_database do
      raise "SURREALDB_TEST_DATABASE must be non-empty and different from SURREALDB_DATABASE"
    end

    test_database
  else
    surreal_database
  end

config :itsm_backend,
       :surrealdb,
       url: required_env.("SURREALDB_URL"),
       namespace: required_env.("SURREALDB_NAMESPACE"),
       database: surreal_database,
       username: required_env.("SURREALDB_USERNAME"),
       password: required_env.("SURREALDB_PASSWORD")

# ------------------------------------------------------------
# Credential vault for provisioned account secrets
#
# The encryption key must remain outside SurrealDB. It is decoded
# and validated by RuntimeConfig at use time.
# ------------------------------------------------------------

credential_key_b64 =
  System.get_env("CREDENTIAL_ENCRYPTION_KEY_B64")

credential_key_version =
  System.get_env("CREDENTIAL_KEY_VERSION") || "v1"

credential_ttl_seconds =
  System.get_env("CREDENTIAL_TTL_SECONDS") || "86400"

case {config_env(), credential_key_b64} do
  {:prod, nil} ->
    raise """
    environment variable CREDENTIAL_ENCRYPTION_KEY_B64 is missing.
    """

  {:prod, value} when is_binary(value) ->
    if String.trim(value) == "" do
      raise """
      environment variable CREDENTIAL_ENCRYPTION_KEY_B64 must not be blank.
      """
    end

  _ ->
    :ok
end

if is_binary(credential_key_b64) and String.trim(credential_key_b64) != "" do
  if String.trim(credential_key_version) == "" do
    raise """
    environment variable CREDENTIAL_KEY_VERSION must not be blank.
    """
  end

  config :itsm_backend,
         :credential_vault,
         key_b64: credential_key_b64,
         key_version: String.trim(credential_key_version),
         ttl_seconds:
           parse_positive_integer_env.(
             "CREDENTIAL_TTL_SECONDS",
             credential_ttl_seconds
           )
end

# ------------------------------------------------------------
# Browser application identity / session configuration
# ------------------------------------------------------------

# Open sign-up is off in production unless the deployment turns it on: every
# account can run Janus's tools, so an internet-facing service must not let
# anyone register (security review, 15 Dec 2026). Development and tests keep it
# on for the onboarding journeys; AUTH_REGISTRATION_ENABLED overrides both.
auth_registration_enabled =
  System.get_env("AUTH_REGISTRATION_ENABLED") ||
    if(config_env() == :prod, do: "false", else: "true")

auth_session_ttl = System.get_env("AUTH_SESSION_TTL_SECONDS") || "604800"
auth_verification_ttl = System.get_env("AUTH_VERIFICATION_TTL_SECONDS") || "86400"
# Wait before another verification email; it doubles after each one, up to the maximum.
auth_verification_resend = System.get_env("AUTH_VERIFICATION_RESEND_SECONDS") || "60"
auth_verification_resend_max = System.get_env("AUTH_VERIFICATION_RESEND_MAX_SECONDS") || "900"
auth_password_reset_ttl = System.get_env("AUTH_PASSWORD_RESET_TTL_SECONDS") || "3600"
auth_cookie_name = System.get_env("AUTH_COOKIE_NAME") || "itsm_session"
auth_cookie_same_site = System.get_env("AUTH_COOKIE_SAME_SITE") || "Lax"

auth_cookie_secure =
  System.get_env("AUTH_COOKIE_SECURE") || if(config_env() == :prod, do: "true", else: "false")

frontend_base_url =
  System.get_env("APP_FRONTEND_URL") ||
    if(config_env() == :prod, do: nil, else: "http://127.0.0.1:8080")

mail_from_email =
  System.get_env("MAIL_FROM_EMAIL") ||
    if(config_env() == :prod, do: nil, else: "no-reply@itsm.local")

mail_from_name = System.get_env("MAIL_FROM_NAME") || "Janus"

admin_emails =
  (System.get_env("AUTH_ADMIN_EMAILS") || "")
  |> String.split(",", trim: true)
  |> Enum.map(&String.trim/1)
  |> Enum.reject(&(&1 == ""))

if config_env() == :prod and is_nil(frontend_base_url),
  do: raise("environment variable APP_FRONTEND_URL is missing.")

if config_env() == :prod and is_nil(mail_from_email),
  do: raise("environment variable MAIL_FROM_EMAIL is missing.")

config :itsm_backend,
       :auth,
       registration_enabled: auth_registration_enabled,
       session_ttl_seconds: auth_session_ttl,
       verification_ttl_seconds: auth_verification_ttl,
       verification_resend_seconds: auth_verification_resend,
       verification_resend_max_seconds: auth_verification_resend_max,
       password_reset_ttl_seconds: auth_password_reset_ttl,
       cookie_name: auth_cookie_name,
       cookie_secure: auth_cookie_secure,
       cookie_same_site: auth_cookie_same_site,
       frontend_base_url: frontend_base_url,
       mail_from_email: mail_from_email,
       mail_from_name: mail_from_name,
       admin_emails: admin_emails,
       ai_context_enabled: System.get_env("AI_JOB_CONTEXT_ENABLED") || "false",
       ai_context_max_turns: System.get_env("AI_JOB_CONTEXT_MAX_TURNS") || "12"

# Online guessing limits within one rolling window: failed sign-ins per account and client
# address, per account over every client (a larger ceiling), and per client address; and
# password-reset requests per client address.
config :itsm_backend,
       :sign_in_guard,
       account_failures: System.get_env("AUTH_SIGN_IN_ACCOUNT_FAILURES") || "5",
       account_ceiling: System.get_env("AUTH_SIGN_IN_ACCOUNT_CEILING") || "20",
       address_failures: System.get_env("AUTH_SIGN_IN_ADDRESS_FAILURES") || "20",
       reset_requests: System.get_env("AUTH_PASSWORD_RESET_REQUESTS") || "5",
       window_seconds: System.get_env("AUTH_SIGN_IN_WINDOW_SECONDS") || "900"

# Reverse proxies (CIDR, comma separated) whose X-Forwarded-For names the client.
# Empty means the immediate peer is the client.
config :itsm_backend,
       :trusted_proxies,
       (System.get_env("TRUSTED_PROXIES") || "")
       |> String.split(",", trim: true)
       |> Enum.map(&String.trim/1)
       |> Enum.reject(&(&1 == ""))

# ------------------------------------------------------------
# Outbound mail transport
#
# MAILER_MODE=local
#   Development-only in-process Swoosh mailbox.
#
# MAILER_MODE=brevo_api
#   Real transactional delivery through Brevo's HTTPS API.
#   Authentication uses a static API key. No SMTP or OAuth
#   refresh-token exchange is involved.
#
# MAILER_MODE=gmail_api
#   Legacy Gmail REST API fallback.
# ------------------------------------------------------------

if config_env() != :test do
  mailer_mode =
    (System.get_env("MAILER_MODE") ||
       if(
         config_env() == :prod,
         do: "brevo_api",
         else: "local"
       ))
    |> String.trim()
    |> String.downcase()

  unless mailer_mode in [
           "local",
           "brevo_api",
           "gmail_api"
         ] do
    raise """
    MAILER_MODE must be one of:
      local
      brevo_api
      gmail_api
    """
  end

  config :itsm_backend,
         :outbound_mail,
         mode: mailer_mode

  case mailer_mode do
    "local" ->
      if config_env() == :prod do
        raise """
        MAILER_MODE=local is not allowed in production.
        """
      end

      config :itsm_backend,
             ItsmBackend.Mailer,
             adapter: Swoosh.Adapters.Local

    "brevo_api" ->
      required_env.("MAIL_FROM_EMAIL")

      config :itsm_backend,
             :brevo_api,
             api_key: required_env.("BREVO_API_KEY")

    "gmail_api" ->
      required_env.("MAIL_FROM_EMAIL")

      config :itsm_backend,
             :gmail_api,
             client_id: required_env.("GMAIL_CLIENT_ID"),
             client_secret: required_env.("GMAIL_CLIENT_SECRET"),
             refresh_token: required_env.("GMAIL_REFRESH_TOKEN")

      config :itsm_backend,
             ItsmBackend.Mailer,
             adapter: Swoosh.Adapters.Gmail
  end

  mail_outbox_enabled =
    case (System.get_env("MAIL_OUTBOX_ENABLED") || "true")
         |> String.trim()
         |> String.downcase() do
      value when value in ["1", "true", "yes", "on"] ->
        true

      value when value in ["0", "false", "no", "off"] ->
        false

      value ->
        raise """
        MAIL_OUTBOX_ENABLED must be true or false, got: #{inspect(value)}
        """
    end

  config :itsm_backend,
         :mail_outbox,
         enabled: mail_outbox_enabled,
         poll_interval_ms:
           (System.get_env("MAIL_OUTBOX_POLL_INTERVAL_MS") || "5000")
           |> then(fn value ->
             parse_positive_integer_env.("MAIL_OUTBOX_POLL_INTERVAL_MS", value)
           end),
         lease_seconds:
           (System.get_env("MAIL_OUTBOX_LEASE_SECONDS") || "60")
           |> then(fn value ->
             parse_positive_integer_env.("MAIL_OUTBOX_LEASE_SECONDS", value)
           end),
         max_attempts:
           (System.get_env("MAIL_OUTBOX_MAX_ATTEMPTS") || "8")
           |> then(fn value ->
             parse_positive_integer_env.("MAIL_OUTBOX_MAX_ATTEMPTS", value)
           end)
end

# ------------------------------------------------------------
# Local mailbox lab. The AI and Maddy deployment must use the same .test domain.
# This setting never enables mailbox creation by itself.
# ------------------------------------------------------------

config :itsm_backend, :mailbox_lab_domain, System.get_env("MAILBOX_LAB_DOMAIN") || "itsm.test"

# Application mail to lab addresses goes through the lab's SMTP submission
# service, authenticated as a lab sender account. Disabled unless both the
# sender address (at the lab domain) and its password are configured, and
# unless the host is loopback: the lab takes the password without TLS.
lab_mail_sender = System.get_env("LAB_MAIL_SENDER")
lab_mail_password = System.get_env("LAB_MAIL_PASSWORD")

config :itsm_backend, :lab_mail,
  enabled: config_env() != :prod and is_binary(lab_mail_sender) and is_binary(lab_mail_password),
  sender: lab_mail_sender,
  password: lab_mail_password,
  host: System.get_env("LAB_MAIL_SMTP_HOST") || "127.0.0.1",
  port:
    (System.get_env("LAB_MAIL_SMTP_PORT") || "1587")
    |> then(fn value -> parse_positive_integer_env.("LAB_MAIL_SMTP_PORT", value) end)

# ------------------------------------------------------------
# Production endpoint
#
# PHX_PUBLIC_URL describes the externally visible origin.
# PORT describes the actual HTTP listener.
# PHX_BIND_IP describes the network interface to bind.
#
# These are intentionally independent deployment concerns.
# ------------------------------------------------------------

if config_env() == :prod do
  secret_key_base =
    required_env.("SECRET_KEY_BASE")

  public_url =
    required_env.("PHX_PUBLIC_URL")
    |> then(fn value ->
      parse_public_url.(
        "PHX_PUBLIC_URL",
        value
      )
    end)

  port =
    required_env.("PORT")
    |> then(fn value ->
      parse_positive_integer_env.(
        "PORT",
        value
      )
    end)

  bind_ip =
    required_env.("PHX_BIND_IP")
    |> then(fn value ->
      parse_bind_ip.(
        "PHX_BIND_IP",
        value
      )
    end)

  config :itsm_backend,
         :dns_cluster_query,
         System.get_env("DNS_CLUSTER_QUERY")

  config :itsm_backend,
         ItsmBackendWeb.Endpoint,
         url: [
           scheme: public_url.scheme,
           host: public_url.host,
           port: public_url.port
         ],
         http: [
           ip: bind_ip,
           port: port
         ],
         secret_key_base: secret_key_base

  # Without an explicit allowlist, the deployment's public host is
  # the only Host value that reaches the router.
  if System.get_env("ALLOWED_HOSTS") in [nil, ""] do
    config :itsm_backend, :allowed_hosts, [public_url.host]
  end
end
