defmodule ItsmBackendWeb.JsonBodiesOnly do
  @moduledoc """
  The API reads JSON bodies only.

  Browsers can send a cross-site form without a CORS preflight only as
  `application/x-www-form-urlencoded`, `multipart/form-data` or `text/plain`.
  Refusing every other body type with 415 before parsing closes login CSRF (a
  foreign page signing the owner into another account) and keeps form and
  multipart parsing (temporary files, large parts) off the unauthenticated
  path. A request without a body (GET, DELETE, an empty POST) passes.
  Security review, 15 December 2026.
  """

  @behaviour Plug

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%{body_params: %Plug.Conn.Unfetched{}} = conn, _opts) do
    if body?(conn) and not json?(conn) do
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(:unsupported_media_type, ~s({"error":"json_body_required"}))
      |> Plug.Conn.halt()
    else
      conn
    end
  end

  # Params already parsed before the endpoint (in-process test connections built from a map): there is no raw
  # body left to parse, exactly as Plug.Parsers treats them. An HTTP request always arrives unfetched.
  def call(conn, _opts), do: conn

  defp body?(conn) do
    case Plug.Conn.get_req_header(conn, "content-length") do
      [length | _] -> String.trim(length) not in ["", "0"]
      [] -> Plug.Conn.get_req_header(conn, "transfer-encoding") != [] or content_type(conn) != nil
    end
  end

  defp json?(conn) do
    case content_type(conn) do
      nil -> false
      type -> type == "application/json" or String.ends_with?(type, "+json")
    end
  end

  defp content_type(conn) do
    case Plug.Conn.get_req_header(conn, "content-type") do
      [value | _] ->
        value |> String.split(";", parts: 2) |> hd() |> String.trim() |> String.downcase()

      [] ->
        nil
    end
  end
end
