defmodule ItsmBackendWeb.WorkflowCheckTestClient do
  @moduledoc false
  # Stands in for the AI's workflow check (`check_workflow/1`): answers what the test put under
  # `:workflow_check_answer` (runnable when nothing was put) and tells the test process each definition it was
  # asked about. Every other call is the plain mock's.
  @behaviour ItsmBackend.AIClient

  alias ItsmBackend.AIClient.Mock

  @impl true
  def check_workflow(definition) do
    send(self(), {:workflow_checked, definition})
    Process.get(:workflow_check_answer, {:ok, %{"runnable" => true}})
  end

  @impl true
  defdelegate run(user_id, message), to: Mock
  @impl true
  defdelegate execute_job(job_id, attempt, user_id, message), to: Mock
  @impl true
  def approve(approval_id, confirm_name \\ nil), do: Mock.approve(approval_id, confirm_name)
  @impl true
  defdelegate reject(approval_id), to: Mock
  @impl true
  defdelegate health(), to: Mock
  @impl true
  defdelegate ready(), to: Mock
  @impl true
  defdelegate integrations(), to: Mock

  @doc "Makes this module the AI client for the calling test, restoring the previous one when it exits."
  def install do
    previous = Application.get_env(:itsm_backend, :ai_client)
    Application.put_env(:itsm_backend, :ai_client, __MODULE__)
    ExUnit.Callbacks.on_exit(fn -> Application.put_env(:itsm_backend, :ai_client, previous) end)
  end
end
