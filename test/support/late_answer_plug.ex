defmodule ItsmBackendWeb.LateAnswerPlug do
  @moduledoc """
  An HTTP server for tests whose answer to one request arrives late.

  Each request is a JSON object with an "id"; the answer is "answer to <id>". The request whose id is `:late_id` is
  answered only after `:delay_ms`. A client that gave up on the late request must never read its answer as the
  answer to a later request. The id, not the arrival order, decides which answer is late.
  """

  import Plug.Conn

  def init(options), do: options

  def call(conn, %{late_id: late_id, delay_ms: delay_ms}) do
    {:ok, body, conn} = read_body(conn)
    id = body |> Jason.decode!() |> Map.fetch!("id")

    if id == late_id do
      # Simulates a storage server that answers after the client's receive timeout.
      receive do
      after
        delay_ms -> :ok
      end
    end

    send_resp(conn, 200, "answer to #{id}")
  end
end
