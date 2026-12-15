defmodule ItsmBackendWeb.RequestGuardsTest do
  @moduledoc """
  The endpoint refuses unknown Host headers, and the internal AI routes are
  reachable only from the networks configured for them.
  """

  use ExUnit.Case, async: false

  import Plug.Test

  alias ItsmBackendWeb.HostAllowlist
  alias ItsmBackendWeb.InternalOnly

  setup do
    original_hosts = Application.get_env(:itsm_backend, :allowed_hosts)
    original_cidrs = Application.get_env(:itsm_backend, :internal_allowed_cidrs)

    on_exit(fn ->
      restore(:allowed_hosts, original_hosts)
      restore(:internal_allowed_cidrs, original_cidrs)
    end)

    :ok
  end

  defp restore(key, nil), do: Application.delete_env(:itsm_backend, key)
  defp restore(key, value), do: Application.put_env(:itsm_backend, key, value)

  defp host_conn(host), do: %{conn(:get, "/api/health") | host: host}

  test "an allowed Host reaches the application" do
    Application.put_env(:itsm_backend, :allowed_hosts, ["janus.example.test"])

    conn = HostAllowlist.call(host_conn("JANUS.EXAMPLE.TEST."), HostAllowlist.init([]))

    refute conn.halted
    assert conn.status == nil
  end

  test "an unknown Host is rejected before routing" do
    Application.put_env(:itsm_backend, :allowed_hosts, ["janus.example.test"])

    conn = HostAllowlist.call(host_conn("attacker.example.test"), HostAllowlist.init([]))

    assert conn.halted
    assert conn.status == 421
    assert conn.resp_body =~ "invalid_host"
  end

  test "the guard is disabled when no hosts are configured" do
    Application.put_env(:itsm_backend, :allowed_hosts, [])

    conn = HostAllowlist.call(host_conn("anything.example.test"), HostAllowlist.init([]))

    refute conn.halted
  end

  test "a loopback AI call passes the internal network guard" do
    Application.put_env(:itsm_backend, :internal_allowed_cidrs, ["127.0.0.0/8", "::1/128"])

    conn =
      InternalOnly.call(
        %{conn(:post, "/api/internal/v1/jobs/1/heartbeat") | remote_ip: {127, 0, 0, 1}},
        InternalOnly.init([])
      )

    refute conn.halted
  end

  test "a non-loopback peer sees the internal route as missing" do
    Application.put_env(:itsm_backend, :internal_allowed_cidrs, ["127.0.0.0/8", "::1/128"])

    conn =
      InternalOnly.call(
        %{conn(:post, "/api/internal/v1/jobs/1/heartbeat") | remote_ip: {203, 0, 113, 9}},
        InternalOnly.init([])
      )

    assert conn.halted
    assert conn.status == 404
  end

  test "a request a reverse proxy relayed is never internal, even from a loopback proxy" do
    # Security review, 15 Dec 2026: Tailscale Serve (and any ingress on the same host) reaches Phoenix from
    # loopback, so the peer address alone would admit every relayed request. A forwarding header means the
    # request came through a proxy on behalf of someone else.
    Application.put_env(:itsm_backend, :internal_allowed_cidrs, ["127.0.0.0/8", "::1/128"])

    for header <- ["x-forwarded-for", "forwarded", "x-forwarded-host", "x-real-ip"] do
      conn =
        conn(:post, "/api/internal/v1/jobs/1/heartbeat")
        |> Map.put(:remote_ip, {127, 0, 0, 1})
        |> Plug.Conn.put_req_header(header, "100.101.1.2")
        |> InternalOnly.call(InternalOnly.init([]))

      assert conn.halted, header
      assert conn.status == 404
    end
  end

  test "a deployment can name an additional AI network" do
    Application.put_env(:itsm_backend, :internal_allowed_cidrs, ["10.20.0.0/16"])

    conn =
      InternalOnly.call(
        %{conn(:post, "/api/internal/v1/jobs/1/heartbeat") | remote_ip: {10, 20, 4, 8}},
        InternalOnly.init([])
      )

    refute conn.halted
  end

  test "an invalid internal range is a configuration error" do
    Application.put_env(:itsm_backend, :internal_allowed_cidrs, ["10.0.0.0/64"])

    assert_raise ItsmBackend.RuntimeConfig.Error, fn ->
      InternalOnly.call(
        %{conn(:post, "/api/internal/v1/jobs/1/heartbeat") | remote_ip: {10, 0, 0, 1}},
        InternalOnly.init([])
      )
    end
  end
end
