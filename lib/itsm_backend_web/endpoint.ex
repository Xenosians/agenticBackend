defmodule ItsmBackendWeb.Endpoint do
  use Phoenix.Endpoint,
    otp_app: :itsm_backend

  @session_options [
    store: :cookie,
    key: "_itsm_backend_key",
    signing_salt: "Qt8cTnFh",
    same_site: "Lax",
    secure: true,
    http_only: true
  ]

  socket "/socket", ItsmBackendWeb.UserSocket,
    auth_token: true,
    websocket: [
      check_origin: {ItsmBackendWeb.SocketAuth, :origin_allowed?, []}
    ],
    longpoll: false

  socket "/ai_socket", ItsmBackendWeb.InternalJobSocket,
    websocket: [connect_info: [:x_headers, :peer_data]],
    longpoll: false

  socket "/live",
         Phoenix.LiveView.Socket,
         websocket: [
           connect_info: [
             session: @session_options
           ]
         ],
         longpoll: [
           connect_info: [
             session: @session_options
           ]
         ]

  plug Plug.Static,
    at: "/",
    from: :itsm_backend,
    gzip: not code_reloading?,
    only: ItsmBackendWeb.static_paths(),
    raise_on_missing_only: code_reloading?

  if code_reloading? do
    plug Phoenix.CodeReloader
  end

  plug Phoenix.LiveDashboard.RequestLogger,
    param_key: "request_logger",
    cookie_key: "request_logger"

  plug Plug.RequestId

  plug Plug.Telemetry,
    event_prefix: [
      :phoenix,
      :endpoint
    ]

  # The API answers only for the host names this deployment serves.
  plug ItsmBackendWeb.HostAllowlist

  # ------------------------------------------------------------
  # Browser frontend boundary
  #
  # Origins are deployment configuration.
  # Methods and headers remain deterministic API policy.
  # ------------------------------------------------------------

  plug CORSPlug,
    origin: &ItsmBackend.RuntimeConfig.cors_origins!/0,
    methods: [
      "GET",
      "POST",
      "PUT",
      "PATCH",
      "DELETE",
      "OPTIONS"
    ],
    headers: [
      "content-type",
      "authorization",
      "x-csrf-token"
    ],
    credentials: true

  # JSON bodies only (security review, 15 Dec 2026): forms and multipart are refused with 415 before parsing
  # (login CSRF, temporary files on the unauthenticated path). The size limit stays Plug's 8 MB: a 2 MB dataset
  # document arrives as base64 or JSON-escaped text inside one JSON request.
  plug ItsmBackendWeb.JsonBodiesOnly

  plug Plug.Parsers,
    parsers: [
      :json
    ],
    pass: [
      "*/*"
    ],
    json_decoder: Phoenix.json_library()

  plug Plug.MethodOverride
  plug Plug.Head

  plug Plug.Session,
       @session_options

  plug ItsmBackendWeb.Router
end
