defmodule ItsmBackendWeb.InternalPeer do
  @moduledoc """
  Whether a caller is the local AI runtime by network: its socket peer is in the
  configured internal networks (`INTERNAL_ALLOWED_CIDRS`, loopback by default)
  and the request carries no reverse-proxy forwarding header.

  Tailscale Serve, nginx and a Kubernetes ingress on the same host all reach
  Phoenix from loopback. A forwarding header means the request was relayed on
  behalf of someone else, so it is never internal, whatever the peer is. Used by
  the internal HTTP routes (`ItsmBackendWeb.InternalOnly`) and the AI socket
  (`ItsmBackendWeb.InternalJobSocket`), which is dispatched before the router.
  """

  import Bitwise

  alias ItsmBackend.RuntimeConfig

  @forwarding_headers ~w(x-forwarded-for forwarded x-forwarded-host x-forwarded-proto x-real-ip)

  @doc "True when `address` is an internal peer and `headers` show no proxy relay."
  @spec internal?(:inet.ip_address() | nil, [{String.t(), String.t()}]) :: boolean()
  def internal?(address, headers) when is_tuple(address) and is_list(headers) do
    not relayed?(headers) and
      Enum.any?(RuntimeConfig.internal_allowed_cidrs!(), &within?(address, &1))
  end

  def internal?(_address, _headers), do: false

  defp relayed?(headers) do
    Enum.any?(headers, fn {name, _value} -> String.downcase(name) in @forwarding_headers end)
  end

  defp within?(address, {network, bits}) when tuple_size(address) == tuple_size(network) do
    width = if tuple_size(address) == 4, do: 32, else: 128
    shift = width - bits
    integer(address) >>> shift == integer(network) >>> shift
  end

  defp within?(_address, _range), do: false

  defp integer({a, b, c, d}), do: (a <<< 24) + (b <<< 16) + (c <<< 8) + d

  defp integer(address) when tuple_size(address) == 8 do
    address
    |> Tuple.to_list()
    |> Enum.reduce(0, fn part, total -> (total <<< 16) + part end)
  end
end
