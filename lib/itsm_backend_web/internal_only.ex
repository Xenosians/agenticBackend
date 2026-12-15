defmodule ItsmBackendWeb.InternalOnly do
  @moduledoc """
  Restricts the AI -> Phoenix internal routes to configured networks.

  Those routes already require the shared `x-internal-token`, but they are
  mounted under `/api` and could otherwise be reached through a reverse
  proxy. They exist for the local AI runtime, so the default is loopback
  only; a multi-host deployment sets `INTERNAL_ALLOWED_CIDRS`. A request a
  reverse proxy relayed (any forwarding header) is never internal, even from
  a loopback proxy such as Tailscale Serve. An unlisted peer receives the same
  404 as a route that does not exist. The rule itself is
  `ItsmBackendWeb.InternalPeer`, shared with the AI socket.
  """

  @behaviour Plug

  alias ItsmBackendWeb.InternalPeer

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    if InternalPeer.internal?(conn.remote_ip, conn.req_headers) do
      conn
    else
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(:not_found, ~s({"error":"not_found"}))
      |> Plug.Conn.halt()
    end
  end
end
