defmodule ItsmBackendWeb.HostAllowlist do
  @moduledoc """
  Rejects requests whose `Host` header is not an allowed deployment host.

  The API is served on loopback and, in the owner's lab, through `tailscale
  serve`. Comparing the Host header against an explicit list removes the
  DNS-rebinding path where a browser is pointed at a name that resolves to
  this service. An empty list disables the guard for tests and embedded use;
  production derives the list from `PHX_PUBLIC_URL` at boot.
  """

  @behaviour Plug

  alias ItsmBackend.RuntimeConfig

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    hosts = RuntimeConfig.allowed_hosts!()

    if hosts == [] or allowed?(conn.host, hosts) do
      conn
    else
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(:misdirected_request, ~s({"error":"invalid_host"}))
      |> Plug.Conn.halt()
    end
  end

  defp allowed?(host, hosts) when is_binary(host) do
    normalized =
      host
      |> String.downcase()
      |> String.trim_trailing(".")

    normalized in hosts
  end

  defp allowed?(_host, _hosts), do: false
end
