defmodule ItsmBackendWeb.InternalJobSocket do
  use Phoenix.Socket

  alias ItsmBackend.RuntimeConfig
  alias ItsmBackendWeb.InternalPeer

  channel "ai_jobs:*", ItsmBackendWeb.JobProgressChannel

  # The socket is dispatched before the router, so the :internal pipeline never runs for it: the same network rule
  # as the internal routes is applied here (security review, 15 Dec 2026), then the shared token.
  @impl true
  def connect(_params, socket, %{x_headers: headers} = connect_info) do
    if InternalPeer.internal?(peer_address(connect_info), headers) and token_matches?(headers),
      do: {:ok, socket},
      else: :error
  end

  def connect(_params, _socket, _connect_info), do: :error

  @impl true
  def id(_socket), do: nil

  # Without peer data (an in-process connection) the peer is the local node itself.
  defp peer_address(%{peer_data: %{address: address}}) when is_tuple(address), do: address
  defp peer_address(_connect_info), do: {127, 0, 0, 1}

  defp token_matches?(headers) do
    provided = for {"x-internal-token", value} <- headers, do: value
    expected = RuntimeConfig.internal_job_token!()

    case provided do
      [token] when is_binary(token) and byte_size(token) == byte_size(expected) ->
        Plug.Crypto.secure_compare(token, expected)

      _ ->
        false
    end
  end
end
