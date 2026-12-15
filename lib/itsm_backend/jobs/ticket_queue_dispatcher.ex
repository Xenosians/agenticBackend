defmodule ItsmBackend.Jobs.TicketQueueDispatcher do
  @moduledoc """
  Turns the owner's ticket auto-work queue into durable jobs (owner, 15 Dec 2026: "a ticket is created, then
  Janus works it automatically").

  The AI owns the queue (`services/ticket_queue.py`): which tickets wait, their attempts, retries and the
  automatic completion. Phoenix stays the only owner of durable jobs. On each tick this worker asks the AI for at
  most one leased claim and, for it:

    1. checks the claim's shape and that its owner is an active account (else releases it with a fixed reason);
    2. creates or reuses the claim's own chat (a deterministic id per attempt; never another account's chat);
    3. creates the durable job with the claim's submission id, so a claim delivered twice is the same job;
    4. binds the job to the claim in the AI. The normal queue worker then runs the job like any chat request,
       with the same approvals, and the AI records its outcome on the queue entry.

  A claim that cannot become a job is released for a later retry. A job whose bind reply is lost is left alone:
  the claim expires in the AI and returns with the same submission id, which maps to this same job, so one ticket
  never runs twice. Nothing here calls a provider or decides an approval.
  """
  use GenServer

  require Logger

  alias ItsmBackend.Auth.SurrealStore, as: Accounts
  alias ItsmBackend.Chats
  alias ItsmBackend.Jobs
  alias ItsmBackend.RuntimeConfig

  @hex32 ~r/\A[0-9a-f]{32}\z/
  @uuid4 ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/
  @ticket_key ~r/\A[A-Z][A-Z0-9_]{0,9}-[1-9][0-9]{0,8}\z/
  @max_message 600

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    state = %{poll_interval_ms: Keyword.fetch!(opts, :poll_interval_ms)}
    send(self(), :tick)
    {:ok, state}
  end

  @impl true
  def handle_info(:tick, state) do
    _ = dispatch_once()
    Process.send_after(self(), :tick, state.poll_interval_ms)
    {:noreply, state}
  end

  @doc """
  Ask for one claim and turn it into a job. Returns `:idle`, `{:dispatched, job_id}`, `{:bind_failed, job_id}`,
  `{:released, reason}` or `{:error, reason}`; never raises.
  """
  def dispatch_once do
    client = RuntimeConfig.ai_client!()

    if function_exported?(client, :ticket_queue_claim, 0) do
      client.ticket_queue_claim() |> handle_claim(client)
    else
      :idle
    end
  rescue
    exception ->
      Logger.warning(
        "ticket queue dispatch failed: #{Exception.format_banner(:error, exception) |> short()}"
      )

      {:error, :dispatch_failed}
  end

  defp handle_claim({:ok, %{"claim" => nil}}, _client), do: :idle

  defp handle_claim({:ok, %{"claim" => claim}}, client) when is_map(claim),
    do: run_claim(claim, client)

  defp handle_claim({:ok, _other}, _client), do: :idle

  defp handle_claim({:error, reason}, _client) do
    Logger.debug("ticket queue claim unavailable: #{inspect(reason) |> short()}")
    {:error, :claim_unavailable}
  end

  defp run_claim(claim, client) do
    with {:ok, checked} <- checked(claim),
         {:ok, user} <- active_owner(checked.owner),
         {:ok, chat} <- chat_for(user, checked),
         {:ok, job} <- create_job(user, chat, checked) do
      bind(client, checked, job)
    else
      {:release, reason} -> release(client, claim, reason)
    end
  end

  defp checked(claim) do
    with token when is_binary(token) <- claim["claim_token"],
         true <- Regex.match?(@hex32, token),
         owner when is_binary(owner) and owner != "" <- claim["owner"],
         true <- String.length(owner) <= 200,
         submission when is_binary(submission) <- claim["submission_id"],
         true <- Regex.match?(@uuid4, submission),
         chat_id when is_binary(chat_id) <- claim["chat_id"],
         true <- Regex.match?(@hex32, chat_id),
         key when is_binary(key) <- claim["ticket_key"],
         true <- Regex.match?(@ticket_key, key),
         message when is_binary(message) <- claim["message"],
         message = String.trim(message),
         true <- message != "" and String.length(message) <= @max_message do
      {:ok,
       %{
         claim_token: token,
         owner: owner,
         submission_id: submission,
         chat_id: chat_id,
         ticket_key: key,
         message: message
       }}
    else
      _ -> {:release, "claim_invalid"}
    end
  end

  defp active_owner(owner) do
    case Accounts.get_user(owner) do
      {:ok, %{"status" => "active"} = user} -> {:ok, ItsmBackend.Auth.public_user(user)}
      _ -> {:release, "owner_unavailable"}
    end
  end

  defp chat_for(user, checked) do
    case Chats.ensure(user, checked.chat_id, "Ticket #{checked.ticket_key} (auto-work)") do
      {:ok, chat} -> {:ok, chat}
      {:error, _} -> {:release, "chat_unavailable"}
    end
  end

  defp create_job(user, chat, checked) do
    case Jobs.create(%{
           "user_id" => user["user_id"],
           "conversation_id" => chat["chat_id"],
           "message" => checked.message,
           "submission_id" => checked.submission_id
         }) do
      {:ok, job} ->
        _ = Chats.touch(chat["chat_id"])
        {:ok, job}

      {:error, reason} ->
        Logger.warning("ticket queue job not created: #{inspect(reason) |> short()}")
        {:release, "job_not_created"}
    end
  end

  defp bind(client, checked, job) do
    case client.ticket_queue_bind(checked.claim_token, job.id, checked.chat_id) do
      {:ok, _} ->
        Logger.info("ticket queue dispatched ticket=#{checked.ticket_key} job_id=#{job.id}")
        {:dispatched, job.id}

      {:error, reason} ->
        # Never release here: the job exists and a release would let a second job run for the same ticket.
        Logger.warning(
          "ticket queue bind unconfirmed job_id=#{job.id}: #{inspect(reason) |> short()}"
        )

        {:bind_failed, job.id}
    end
  end

  defp release(client, claim, reason) do
    token = claim["claim_token"]

    if is_binary(token) and Regex.match?(@hex32, token) do
      _ = client.ticket_queue_release(token, reason)
    end

    Logger.info("ticket queue claim released reason=#{reason}")
    {:released, reason}
  end

  defp short(text), do: String.slice(text, 0, 200)
end
