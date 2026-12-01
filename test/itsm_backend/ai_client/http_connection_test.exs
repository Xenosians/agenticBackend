defmodule ItsmBackend.AIClient.HTTPConnectionTest do
  # A real socket server (Req.Test's plug never reaches Finch's pool, so it
  # cannot show connection reuse). Owner-visible failure this guards
  # (1 Dec 2026): Phoenix put a connection back in its pool after a receive
  # timeout while the AI was still answering on it; the next AI call was
  # written behind the late answer and got it (or waited), so a Kali
  # proposal reached the AI 21 minutes late after Phoenix had answered 503.
  use ExUnit.Case, async: false

  alias ItsmBackend.AIClient.HTTP

  setup do
    previous_ai_service = Application.get_env(:itsm_backend, :ai_service)
    previous_token = Application.get_env(:itsm_backend, :internal_job_token)

    {:ok, listen} =
      :gen_tcp.listen(0, [
        :binary,
        packet: :raw,
        active: false,
        reuseaddr: true,
        ip: {127, 0, 0, 1}
      ])

    {:ok, port} = :inet.port(listen)
    test_pid = self()
    server = spawn_link(fn -> accept_loop(listen, test_pid, 0) end)

    Application.put_env(:itsm_backend, :internal_job_token, "test-internal-token")

    Application.put_env(
      :itsm_backend,
      :ai_service,
      base_url: "http://127.0.0.1:#{port}",
      run_timeout_ms: 300,
      execute_timeout_ms: 300,
      health_timeout_ms: 300,
      ready_timeout_ms: 300
    )

    on_exit(fn ->
      Process.exit(server, :kill)
      :gen_tcp.close(listen)
      restore(:ai_service, previous_ai_service)
      restore(:internal_job_token, previous_token)
    end)

    :ok
  end

  test "a call after a receive timeout gets its own answer on a new connection, never the late one" do
    # The first request's answer arrives after the client gave up on it.
    assert {:error, {:request_failed, %Req.TransportError{reason: :timeout}}} =
             HTTP.approval_outcome("slow-approval")

    # The next call must be answered for itself: on a fresh connection, not
    # written behind the late answer on the timed-out one.
    assert {:ok, %{"approval" => "fast-approval"}} = HTTP.approval_outcome("fast-approval")

    assert_receive {:connection, 1, "/v1/approvals/slow-approval"}, 1_000
    assert_receive {:connection, connection, "/v1/approvals/fast-approval"}, 1_000
    assert connection != 1
  end

  test "every AI client call opens its own connection" do
    assert {:ok, _} = HTTP.approval_outcome("first")
    assert {:ok, _} = HTTP.approval_outcome("second")

    assert_receive {:connection, first, "/v1/approvals/first"}, 1_000
    assert_receive {:connection, second, "/v1/approvals/second"}, 1_000
    assert first != second
  end

  # ------------------------------------------------------------
  # A tiny HTTP/1.1 server: each connection serves requests until it is
  # closed; "slow-" approvals are answered 600 ms late (after the client's
  # 300 ms receive timeout), every other request at once. Each request is
  # reported to the test with the number of the connection it came on.
  # ------------------------------------------------------------

  defp accept_loop(listen, test_pid, count) do
    case :gen_tcp.accept(listen) do
      {:ok, socket} ->
        number = count + 1
        pid = spawn(fn -> serve(socket, test_pid, number, "") end)
        :gen_tcp.controlling_process(socket, pid)
        accept_loop(listen, test_pid, number)

      {:error, _} ->
        :ok
    end
  end

  defp serve(socket, test_pid, number, buffer) do
    case :binary.split(buffer, "\r\n\r\n") do
      [head, rest] ->
        [request_line | _] = String.split(head, "\r\n")
        [_method, path, _version] = String.split(request_line, " ")
        send(test_pid, {:connection, number, path})
        id = path |> String.split("/") |> List.last()
        if String.starts_with?(id, "slow-"), do: Process.sleep(600)
        body = Jason.encode!(%{"approval" => id})

        :gen_tcp.send(
          socket,
          "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: " <>
            "#{byte_size(body)}\r\n\r\n" <> body
        )

        serve(socket, test_pid, number, rest)

      [_incomplete] ->
        case :gen_tcp.recv(socket, 0, 5_000) do
          {:ok, data} -> serve(socket, test_pid, number, buffer <> data)
          {:error, _} -> :gen_tcp.close(socket)
        end
    end
  end

  defp restore(key, nil), do: Application.delete_env(:itsm_backend, key)
  defp restore(key, value), do: Application.put_env(:itsm_backend, key, value)
end
