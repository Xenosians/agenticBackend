defmodule ItsmBackend.AIClient.JobContract do
  @moduledoc """
  Contract enforcement for the durable Phoenix-to-AI execution
  handshake.

  JSON Schema validates the wire structure.

  This module additionally validates semantic correlation between
  the request Phoenix sent and the acknowledgement returned by AI.
  """

  alias ItsmBackend.Contracts
  alias ItsmBackend.Jobs.WorkflowContract

  # ------------------------------------------------------------
  # Execute request
  # ------------------------------------------------------------

  @spec build_execute_request(term(), term(), term(), term()) ::
          {:ok, map()} | {:error, {:invalid_ai_job_execute_request, term()}}
  def build_execute_request(job_id, attempt, user_id, message) do
    build_execute_request(job_id, attempt, user_id, message, [])
  end

  @spec build_execute_request(term(), term(), term(), term(), term()) ::
          {:ok, map()} | {:error, {:invalid_ai_job_execute_request, term()}}
  def build_execute_request(
        job_id,
        attempt,
        user_id,
        message,
        context
      ) do
    build_execute_request(job_id, attempt, user_id, message, context, nil)
  end

  @spec build_execute_request(term(), term(), term(), term(), term(), term()) ::
          {:ok, map()} | {:error, {:invalid_ai_job_execute_request, term()}}
  def build_execute_request(job_id, attempt, user_id, message, context, workflow_binding) do
    payload = %{
      "job_id" => job_id,
      "attempt" => attempt,
      "user_id" => user_id,
      "message" => message
    }

    payload =
      case context do
        [] -> payload
        value -> Map.put(payload, "context", value)
      end

    with {:ok, payload} <- put_workflow_binding(payload, workflow_binding),
         :ok <- Contracts.validate(:ai_job_execute_request, payload) do
      {:ok, payload}
    else
      {:error, reason} -> {:error, {:invalid_ai_job_execute_request, reason}}
    end
  end

  defp put_workflow_binding(payload, nil), do: {:ok, payload}

  defp put_workflow_binding(payload, binding) when is_map(binding) do
    allowed = ["workflow_contract", "workflow_contract_hash", "submission_id"]
    contract = Map.get(binding, "workflow_contract")
    hash = Map.get(binding, "workflow_contract_hash")
    submission_id = Map.get(binding, "submission_id")

    with true <- Enum.all?(Map.keys(binding), &(&1 in allowed)),
         :ok <- WorkflowContract.validate_binding(contract, hash),
         :ok <- validate_submission_id(submission_id) do
      payload = if contract, do: Map.put(payload, "workflow_contract", contract), else: payload
      payload = if hash, do: Map.put(payload, "workflow_contract_hash", hash), else: payload

      payload =
        if submission_id, do: Map.put(payload, "submission_id", submission_id), else: payload

      {:ok, payload}
    else
      false -> {:error, :invalid_workflow_binding}
      {:error, _} = error -> error
    end
  end

  defp put_workflow_binding(_, _), do: {:error, :invalid_workflow_binding}

  defp validate_submission_id(nil), do: :ok

  defp validate_submission_id(value) when is_binary(value) do
    if Regex.match?(
         ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/,
         value
       ),
       do: :ok,
       else: {:error, :invalid_submission_id}
  end

  defp validate_submission_id(_), do: {:error, :invalid_submission_id}

  # ------------------------------------------------------------
  # Execute acknowledgement
  # ------------------------------------------------------------

  @spec validate_accepted(
          String.t(),
          pos_integer(),
          term()
        ) ::
          {:ok, map()}
          | {:error, term()}
  def validate_accepted(
        expected_job_id,
        expected_attempt,
        body
      )
      when is_binary(expected_job_id) and
             is_integer(expected_attempt) and
             expected_attempt > 0 and
             is_map(body) do
    with :ok <-
           validate_ack_contract(body),
         :ok <-
           validate_job_id(
             expected_job_id,
             body
           ),
         :ok <-
           validate_attempt(
             expected_attempt,
             body
           ) do
      {:ok, body}
    end
  end

  def validate_accepted(
        expected_job_id,
        expected_attempt,
        body
      ) do
    {:error,
     {
       :invalid_ai_job_ack,
       :invalid_validation_input,
       expected_job_id,
       expected_attempt,
       body
     }}
  end

  # ------------------------------------------------------------
  # Schema validation
  # ------------------------------------------------------------

  defp validate_ack_contract(body) do
    case Contracts.validate(
           :ai_job_accepted,
           body
         ) do
      :ok ->
        :ok

      {:error, reason} ->
        {:error,
         {
           :invalid_ai_job_ack,
           :contract_violation,
           reason
         }}
    end
  end

  # ------------------------------------------------------------
  # Correlation validation
  # ------------------------------------------------------------

  defp validate_job_id(
         expected_job_id,
         %{
           "job_id" => expected_job_id
         }
       ) do
    :ok
  end

  defp validate_job_id(
         expected_job_id,
         %{
           "job_id" => actual_job_id
         }
       ) do
    {:error,
     {
       :invalid_ai_job_ack,
       :job_id_mismatch,
       expected_job_id,
       actual_job_id
     }}
  end

  defp validate_attempt(
         expected_attempt,
         %{
           "attempt" => expected_attempt
         }
       ) do
    :ok
  end

  defp validate_attempt(
         expected_attempt,
         %{
           "attempt" => actual_attempt
         }
       ) do
    {:error,
     {
       :invalid_ai_job_ack,
       :attempt_mismatch,
       expected_attempt,
       actual_attempt
     }}
  end
end
