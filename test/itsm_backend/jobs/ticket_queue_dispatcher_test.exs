defmodule ItsmBackend.Jobs.TicketQueueDispatcherTest do
  @moduledoc """
  Phoenix runs the owner's ticket auto-work queue (owner, 15 Dec 2026: "a ticket is created, then Janus works it
  automatically"). The AI owns the queue; this dispatcher only turns one leased claim into one durable job:

    * the claim names the exact owner, chat id and submission id, so the same claim always becomes the same job;
    * the chat is created on first use under the claim's owner, never another account's chat;
    * the job is bound back to the claim before anything else, and a claim Phoenix could not turn into a job is
      released for a later retry;
    * a claim for an account that does not exist or is not active is released, never run.
  """
  use ExUnit.Case, async: false
  @behaviour ItsmBackend.AIClient

  alias ItsmBackend.Chats
  alias ItsmBackend.Jobs
  alias ItsmBackend.Jobs.TicketQueueDispatcher
  alias ItsmBackendWeb.AuthTestSupport

  setup do
    keys = [
      :ai_client,
      :ticket_queue_test_pid,
      :ticket_queue_claim,
      :ticket_queue_bind,
      :ticket_queue_chats_to_clear
    ]

    previous = Map.new(keys, &{&1, Application.fetch_env(:itsm_backend, &1)})
    Application.put_env(:itsm_backend, :ai_client, __MODULE__)
    Application.put_env(:itsm_backend, :ticket_queue_test_pid, self())
    Application.delete_env(:itsm_backend, :ticket_queue_bind)
    Application.delete_env(:itsm_backend, :ticket_queue_chats_to_clear)

    on_exit(fn ->
      Enum.each(previous, fn
        {key, {:ok, value}} -> Application.put_env(:itsm_backend, key, value)
        {key, :error} -> Application.delete_env(:itsm_backend, key)
      end)
    end)

    %{identity: AuthTestSupport.authenticated_identity!()}
  end

  # ---------------------------------------------------------------- AI client stand-in

  @impl true
  def ready, do: {:ok, %{"status" => "ready"}}
  @impl true
  def health, do: {:ok, %{"status" => "ok"}}
  @impl true
  def run(_, _), do: {:error, :not_used}
  @impl true
  def approve(_, _ \\ nil), do: {:error, :not_used}
  @impl true
  def reject(_), do: {:error, :not_used}
  @impl true
  def integrations, do: {:error, :not_used}
  @impl true
  def execute_job(_, _, _, _), do: {:error, :not_used}

  @impl true
  def ticket_queue_claim do
    notify({:claim_requested})

    Application.get_env(
      :itsm_backend,
      :ticket_queue_claim,
      {:ok, %{"claim" => nil, "paused" => false}}
    )
  end

  @impl true
  def ticket_queue_bind(claim_token, job_id, chat_id) do
    notify({:bind, claim_token, job_id, chat_id})
    Application.get_env(:itsm_backend, :ticket_queue_bind, {:ok, %{"state" => "dispatched"}})
  end

  @impl true
  def ticket_queue_release(claim_token, reason) do
    notify({:release, claim_token, reason})
    {:ok, %{"state" => "queued"}}
  end

  @impl true
  def ticket_queue_chats_to_clear do
    notify({:chats_requested})
    Application.get_env(:itsm_backend, :ticket_queue_chats_to_clear, {:ok, %{"chats" => []}})
  end

  @impl true
  def ticket_queue_chat_cleared(entry_id, chat_id, outcome) do
    notify({:chat_cleared, entry_id, chat_id, outcome})
    {:ok, %{"chat_clear" => "done"}}
  end

  defp notify(message),
    do: send(Application.fetch_env!(:itsm_backend, :ticket_queue_test_pid), message)

  defp claim(owner, overrides \\ %{}) do
    Map.merge(
      %{
        "entry_id" => "a1b2c3d4e5f6",
        "ticket_key" => "SUP-31",
        "owner" => owner,
        "message" => "Start VM 105 on node hummingbird for SUP-31",
        "submission_id" => ItsmBackend.SubmissionTestSupport.identity(),
        "chat_id" => random_hex(16),
        "claim_token" => random_hex(16),
        "attempt" => 1,
        "max_attempts" => 3
      },
      overrides
    )
  end

  defp random_hex(bytes), do: bytes |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)

  # ---------------------------------------------------------------- behaviour

  test "an empty or paused queue creates nothing" do
    assert TicketQueueDispatcher.dispatch_once() == :idle

    Application.put_env(
      :itsm_backend,
      :ticket_queue_claim,
      {:ok, %{"claim" => nil, "paused" => true}}
    )

    assert TicketQueueDispatcher.dispatch_once() == :idle
    refute_received {:bind, _, _, _}
    refute_received {:release, _, _}
  end

  test "a claim becomes one durable job in the claim's own new chat, bound before anything else",
       %{identity: identity} do
    owner = identity.user["user_id"]
    claimed = claim(owner)
    Application.put_env(:itsm_backend, :ticket_queue_claim, {:ok, %{"claim" => claimed}})

    assert {:dispatched, job_id} = TicketQueueDispatcher.dispatch_once()
    chat_id = claimed["chat_id"]
    claim_token = claimed["claim_token"]
    assert_received {:bind, ^claim_token, ^job_id, ^chat_id}

    assert {:ok, job} = Jobs.get(job_id)
    assert job.user_id == owner
    assert job.conversation_id == chat_id
    assert job.message == claimed["message"]
    assert job.submission_id == claimed["submission_id"]
    assert job.status == "pending"

    assert {:ok, chat} = Chats.get_authorized(identity.user, chat_id)
    assert chat["title"] =~ "SUP-31"
  end

  test "the same claim delivered twice is the same job, never a second one", %{identity: identity} do
    claimed = claim(identity.user["user_id"])
    Application.put_env(:itsm_backend, :ticket_queue_claim, {:ok, %{"claim" => claimed}})

    assert {:dispatched, first} = TicketQueueDispatcher.dispatch_once()
    assert {:dispatched, ^first} = TicketQueueDispatcher.dispatch_once()
  end

  test "a claim for an unknown account is released and nothing runs" do
    claimed = claim("no-such-account-#{System.unique_integer([:positive])}")
    Application.put_env(:itsm_backend, :ticket_queue_claim, {:ok, %{"claim" => claimed}})

    assert TicketQueueDispatcher.dispatch_once() == {:released, "owner_unavailable"}
    claim_token = claimed["claim_token"]
    assert_received {:release, ^claim_token, "owner_unavailable"}
    refute_received {:bind, _, _, _}
  end

  test "a chat that belongs to another account is never used; the claim is released",
       %{identity: identity} do
    other = AuthTestSupport.authenticated_identity!()
    claimed = claim(identity.user["user_id"], %{"chat_id" => other.chat["chat_id"]})
    Application.put_env(:itsm_backend, :ticket_queue_claim, {:ok, %{"claim" => claimed}})

    assert TicketQueueDispatcher.dispatch_once() == {:released, "chat_unavailable"}
    refute_received {:bind, _, _, _}
  end

  test "a malformed claim is released with a fixed reason and creates nothing", %{
    identity: identity
  } do
    claimed = claim(identity.user["user_id"], %{"submission_id" => "not-a-uuid"})
    Application.put_env(:itsm_backend, :ticket_queue_claim, {:ok, %{"claim" => claimed}})

    assert TicketQueueDispatcher.dispatch_once() == {:released, "claim_invalid"}
    claim_token = claimed["claim_token"]
    assert_received {:release, ^claim_token, "claim_invalid"}
  end

  test "a failed bind leaves the job for the queue's own recovery and reports it", %{
    identity: identity
  } do
    claimed = claim(identity.user["user_id"])
    Application.put_env(:itsm_backend, :ticket_queue_claim, {:ok, %{"claim" => claimed}})
    Application.put_env(:itsm_backend, :ticket_queue_bind, {:error, :timeout})

    # The job exists and is idempotent: the claim expires in the AI, comes back with the same submission id and
    # binds to this same job then. Releasing now would let a second job run for one ticket.
    assert {:bind_failed, job_id} = TicketQueueDispatcher.dispatch_once()
    assert {:ok, _job} = Jobs.get(job_id)
    refute_received {:release, _, _}
  end

  test "an AI that cannot be asked creates nothing and is reported" do
    Application.put_env(:itsm_backend, :ticket_queue_claim, {:error, :econnrefused})
    assert TicketQueueDispatcher.dispatch_once() == {:error, :claim_unavailable}
  end

  test "the worker polls on its own and stops cleanly" do
    pid = start_supervised!({TicketQueueDispatcher, [poll_interval_ms: 50]})
    assert_receive {:claim_requested}, 1_000
    assert_receive {:claim_requested}, 1_000
    assert Process.alive?(pid)
  end

  # ---------------------------------------------------------------- clearing finished chats
  # Owner, 21 Dec 2026: "if janus succeed then clear the chat on auto ticketing (what i meant by auto is janus auto
  # delegate everything) and also the jira ticket". The AI lists the auto-work chats of tickets Janus finished on its
  # own; Phoenix archives each one (the chat leaves the sidebar, its record stays) and reports the outcome once.

  defp auto_work_chat(identity, key) do
    chat_id = random_hex(16)
    {:ok, chat} = Chats.ensure(identity.user, chat_id, "Ticket #{key} (auto-work)")
    chat
  end

  defp listed(identity, chat, key \\ "SUP-60") do
    %{
      "entry_id" => "a1b2c3d4e5f6",
      "chat_id" => chat["chat_id"],
      "owner" => identity.user["user_id"],
      "ticket_key" => key
    }
  end

  test "a chat of a ticket Janus finished on its own is archived and reported once",
       %{identity: identity} do
    chat = auto_work_chat(identity, "SUP-60")
    row = listed(identity, chat)
    Application.put_env(:itsm_backend, :ticket_queue_chats_to_clear, {:ok, %{"chats" => [row]}})

    assert TicketQueueDispatcher.clear_finished_chats() == {:cleared, 1}
    chat_id = chat["chat_id"]
    assert_received {:chat_cleared, "a1b2c3d4e5f6", ^chat_id, "cleared"}
    {:ok, chats} = Chats.list(identity.user)
    refute Enum.any?(chats, &(&1["chat_id"] == chat_id))
  end

  test "a chat that no longer exists is reported gone" do
    identity = AuthTestSupport.authenticated_identity!()

    row = %{
      "entry_id" => "a1b2c3d4e5f6",
      "chat_id" => random_hex(16),
      "owner" => identity.user["user_id"],
      "ticket_key" => "SUP-60"
    }

    Application.put_env(:itsm_backend, :ticket_queue_chats_to_clear, {:ok, %{"chats" => [row]}})
    assert TicketQueueDispatcher.clear_finished_chats() == {:cleared, 0}
    chat_id = row["chat_id"]
    assert_received {:chat_cleared, "a1b2c3d4e5f6", ^chat_id, "gone"}
  end

  test "a chat that is not this ticket's auto-work chat of the owner is never archived",
       %{identity: identity} do
    other = AuthTestSupport.authenticated_identity!()
    # Another account's chat, a chat with the wrong ticket, and an ordinary chat of the owner.
    foreign = auto_work_chat(other, "SUP-60")
    wrong_ticket = auto_work_chat(identity, "SUP-61")
    ordinary = identity.chat

    rows = [listed(identity, foreign), listed(identity, wrong_ticket), listed(identity, ordinary)]
    Application.put_env(:itsm_backend, :ticket_queue_chats_to_clear, {:ok, %{"chats" => rows}})

    assert TicketQueueDispatcher.clear_finished_chats() == {:cleared, 0}

    for chat <- [foreign, wrong_ticket, ordinary] do
      chat_id = chat["chat_id"]
      assert_received {:chat_cleared, "a1b2c3d4e5f6", ^chat_id, "refused"}
    end

    {:ok, own} = Chats.list(identity.user)
    assert Enum.any?(own, &(&1["chat_id"] == wrong_ticket["chat_id"]))
    assert Enum.any?(own, &(&1["chat_id"] == ordinary["chat_id"]))
    {:ok, theirs} = Chats.list(other.user)
    assert Enum.any?(theirs, &(&1["chat_id"] == foreign["chat_id"]))
  end

  test "a malformed row is skipped and nothing is reported for it", %{identity: identity} do
    rows = [
      %{"entry_id" => "x", "chat_id" => "y", "owner" => identity.user["user_id"]},
      "not a map"
    ]

    Application.put_env(:itsm_backend, :ticket_queue_chats_to_clear, {:ok, %{"chats" => rows}})
    assert TicketQueueDispatcher.clear_finished_chats() == {:cleared, 0}
    refute_received {:chat_cleared, _, _, _}
  end

  test "an AI that cannot list chats clears nothing" do
    Application.put_env(:itsm_backend, :ticket_queue_chats_to_clear, {:error, :econnrefused})
    assert TicketQueueDispatcher.clear_finished_chats() == {:error, :chats_unavailable}
  end

  test "each tick also clears finished chats" do
    start_supervised!({TicketQueueDispatcher, [poll_interval_ms: 50]})
    assert_receive {:chats_requested}, 1_000
  end
end
