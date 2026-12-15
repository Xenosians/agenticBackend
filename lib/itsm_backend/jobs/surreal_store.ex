defmodule ItsmBackend.Jobs.SurrealStore do
  @moduledoc """
  SurrealDB persistence adapter for AI jobs.

  Handles durable create, read, update, queue claiming,
  processing-lease renewal, expired-processing discovery,
  and compare-and-set recovery operations.
  """

  alias ItsmBackend.Jobs.Job
  alias ItsmBackend.Jobs.WorkflowContract
  alias ItsmBackend.Surreal

  @table "job"

  # A chat runs one turn at a time: its next turn becomes claimable only when
  # no earlier turn of that chat is running or waiting for the owner's
  # approval. An open approval must be decided first, so the next turn
  # cannot overtake it with stale context. Both queries below apply the rule;
  # the claim applies it atomically.
  @busy_chat_statuses ~s(["processing", "waiting_approval"])

  # ------------------------------------------------------------
  # Pending work discovery
  # ------------------------------------------------------------

  @spec pending?() ::
          {:ok, boolean()}
          | {:error, term()}

  def pending? do
    statement = """
    SELECT id
    FROM job
    WHERE status = "pending"
      AND conversation_id NOTINSIDE (
        SELECT VALUE conversation_id
        FROM job
        WHERE status INSIDE #{@busy_chat_statuses}
          AND type::is_string(conversation_id)
      )
    LIMIT 1;
    """

    with {:ok, response} <-
           Surreal.query(statement),
         {:ok, result} <-
           extract_result(response) do
      case result do
        nil ->
          {:ok, false}

        [] ->
          {:ok, false}

        [_ | _] ->
          {:ok, true}

        record when is_map(record) ->
          {:ok, true}

        other ->
          {:error,
           {
             :unexpected_pending_probe,
             other
           }}
      end
    end
  end

  # ------------------------------------------------------------
  # Queue claiming
  # ------------------------------------------------------------

  @spec claim_oldest(pos_integer()) ::
          {:ok, Job.t() | nil}
          | {:error, term()}

  def claim_oldest(lease_seconds)
      when is_integer(lease_seconds) and
             lease_seconds > 0 do
    claimed_at =
      DateTime.utc_now()
      |> DateTime.truncate(:microsecond)

    lease_expires_at =
      DateTime.add(
        claimed_at,
        lease_seconds,
        :second
      )

    statement = """
    UPDATE (
      SELECT id, created_at
      FROM job
      WHERE status = "pending"
        AND conversation_id NOTINSIDE (
          SELECT VALUE conversation_id
          FROM job
          WHERE status INSIDE #{@busy_chat_statuses}
            AND type::is_string(conversation_id)
        )
      ORDER BY created_at ASC
      LIMIT 1
    )
    SET
      status = "processing",
      attempts = attempts + 1,
      claimed_at = $claimed_at,
      lease_expires_at = $lease_expires_at
    RETURN AFTER;
    """

    params = %{
      "claimed_at" => encode_datetime(claimed_at),
      "lease_expires_at" => encode_datetime(lease_expires_at)
    }

    with {:ok, response} <-
           Surreal.query(
             statement,
             params
           ),
         {:ok, result} <-
           extract_result(response) do
      case result do
        [] ->
          {:ok, nil}

        nil ->
          {:ok, nil}

        [record]
        when is_map(record) ->
          deserialize(record)

        record
        when is_map(record) ->
          deserialize(record)

        other ->
          {:error,
           {
             :unexpected_claim_result,
             other
           }}
      end
    end
  end

  def claim_oldest(lease_seconds) do
    {:error,
     {
       :invalid_lease_seconds,
       lease_seconds
     }}
  end

  # ------------------------------------------------------------
  # Processing lease renewal
  #
  # A heartbeat may renew only:
  #
  # - the exact durable job
  # - the exact current attempt
  # - while the job is still processing
  # - while its existing lease has not already expired
  #
  # The conditional UPDATE is the authority.
  #
  # No read-then-write resurrection is allowed.
  # ------------------------------------------------------------

  @spec renew_processing_lease(
          String.t(),
          pos_integer(),
          pos_integer()
        ) ::
          {:ok, Job.t() | nil}
          | {:error, term()}
  def renew_processing_lease(
        job_id,
        attempt,
        lease_seconds
      )
      when is_binary(job_id) and
             is_integer(attempt) and
             attempt > 0 and
             is_integer(lease_seconds) and
             lease_seconds > 0 do
    now =
      DateTime.utc_now()
      |> DateTime.truncate(:microsecond)

    lease_expires_at =
      DateTime.add(
        now,
        lease_seconds,
        :second
      )

    statement = """
    UPDATE ONLY type::record($table, $id)
    SET
      lease_expires_at = $lease_expires_at
    WHERE
      status = "processing"
      AND attempts = $attempt
      AND lease_expires_at > $now
    RETURN AFTER;
    """

    params = %{
      "table" => @table,
      "id" => job_id,
      "attempt" => attempt,
      "now" => encode_datetime(now),
      "lease_expires_at" => encode_datetime(lease_expires_at)
    }

    with {:ok, response} <-
           Surreal.query(
             statement,
             params
           ),
         {:ok, result} <-
           extract_result(response) do
      case result do
        nil ->
          {:ok, nil}

        [] ->
          {:ok, nil}

        record
        when is_map(record) ->
          deserialize(record)

        [record]
        when is_map(record) ->
          deserialize(record)

        other ->
          {:error,
           {
             :unexpected_lease_renewal_result,
             other
           }}
      end
    end
  end

  def renew_processing_lease(
        job_id,
        attempt,
        lease_seconds
      ) do
    {:error,
     {
       :invalid_lease_renewal,
       job_id,
       attempt,
       lease_seconds
     }}
  end

  # ------------------------------------------------------------
  # Expired processing discovery
  # ------------------------------------------------------------

  @spec find_oldest_expired_processing(DateTime.t()) ::
          {:ok, Job.t() | nil}
          | {:error, term()}
  def find_oldest_expired_processing(now \\ DateTime.utc_now())

  def find_oldest_expired_processing(%DateTime{} = now) do
    now =
      DateTime.truncate(
        now,
        :microsecond
      )

    statement = """
    SELECT *
    FROM job
    WHERE
      status = "processing"
      AND lease_expires_at <= $now
    ORDER BY lease_expires_at ASC
    LIMIT 1;
    """

    params = %{
      "now" => encode_datetime(now)
    }

    with {:ok, response} <-
           Surreal.query(
             statement,
             params
           ),
         {:ok, result} <-
           extract_result(response) do
      case result do
        nil ->
          {:ok, nil}

        [] ->
          {:ok, nil}

        record
        when is_map(record) ->
          deserialize(record)

        [record]
        when is_map(record) ->
          deserialize(record)

        other ->
          {:error,
           {
             :unexpected_expired_processing_result,
             other
           }}
      end
    end
  end

  def find_oldest_expired_processing(now) do
    {:error,
     {
       :invalid_recovery_time,
       now
     }}
  end

  # ------------------------------------------------------------
  # Compare-and-set processing failure
  # ------------------------------------------------------------

  @spec fail_processing_if_current(
          Job.t(),
          String.t()
        ) ::
          {:ok, Job.t() | nil}
          | {:error, term()}
  def fail_processing_if_current(
        %Job{} = job,
        error
      ) do
    fail_processing_if_current(job, error, "outcome_unknown")
  end

  @spec fail_processing_if_current(Job.t(), String.t(), String.t()) ::
          {:ok, Job.t() | nil} | {:error, term()}
  def fail_processing_if_current(
        %Job{
          status: "processing"
        } = job,
        error,
        status
      )
      when is_binary(error) and status in ["failed", "outcome_unknown"] do
    failed_job =
      Job.put_error(
        job,
        error
      )

    with {:ok, failed_job} <-
           Job.transition(
             failed_job,
             status
           ) do
      statement = """
      UPDATE type::record($table, $id)
      SET
        status = $status,
        error = $error,
        completed_at = $completed_at,
        lease_expires_at = $cleared_lease
      WHERE
        status = "processing"
        AND attempts = $attempts
        AND claimed_at = $claimed_at
        AND lease_expires_at = $expected_lease_expires_at
      RETURN AFTER;
      """

      params = %{
        "table" => @table,
        "id" => job.id,
        "attempts" => job.attempts,
        "claimed_at" => encode_datetime(job.claimed_at),
        "expected_lease_expires_at" => encode_datetime(job.lease_expires_at),
        "error" => failed_job.error,
        "status" => status,
        "completed_at" => encode_datetime(failed_job.completed_at),
        "cleared_lease" => nil
      }

      with {:ok, response} <-
             Surreal.query(
               statement,
               params
             ),
           {:ok, result} <-
             extract_result(response) do
        case result do
          nil ->
            {:ok, nil}

          [] ->
            {:ok, nil}

          record
          when is_map(record) ->
            deserialize(record)

          [record]
          when is_map(record) ->
            deserialize(record)

          other ->
            {:error,
             {
               :unexpected_recovery_result,
               other
             }}
        end
      end
    end
  end

  def fail_processing_if_current(
        %Job{} = job,
        _error,
        _status
      ) do
    {:error,
     {
       :job_not_processing,
       job.status
     }}
  end

  # ------------------------------------------------------------
  # Create
  # ------------------------------------------------------------

  @spec create(Job.t()) ::
          {:ok, Job.t()}
          | {:error, term()}
  def create(%Job{} = job) do
    statement = """
    CREATE ONLY type::record($table, $id)
    CONTENT $data
    RETURN AFTER;
    """

    params = %{
      "table" => @table,
      "id" => job.id,
      "data" => serialize(job)
    }

    with {:ok, response} <-
           Surreal.query(
             statement,
             params
           ),
         {:ok, record} <-
           extract_single_result(response),
         {:ok, stored_job} <-
           deserialize(record) do
      {:ok, stored_job}
    end
  end

  @doc "Creates one submission atomically, or verifies the existing immutable request binding."
  def create_idempotent(%Job{} = requested) do
    case create(requested) do
      {:ok, stored} ->
        {:ok, stored}

      {:error, create_error} ->
        # CREATE on a deterministic record ID is the uniqueness boundary.
        # Never UPSERT: replay must not reset attempts, results or approvals.
        # A failed write response can also mean the write already committed.
        case get(requested.id) do
          {:ok, stored} ->
            if stored.user_id == requested.user_id and
                 stored.conversation_id == requested.conversation_id and
                 stored.message == requested.message and
                 stored.workflow_contract == requested.workflow_contract and
                 stored.workflow_contract_hash == requested.workflow_contract_hash do
              {:ok, stored}
            else
              {:error, :submission_conflict}
            end

          {:error, _read_error} ->
            {:error, {:submission_outcome_unknown, create_error}}
        end
    end
  end

  # ------------------------------------------------------------
  # Get
  # ------------------------------------------------------------

  @spec get(String.t()) ::
          {:ok, Job.t()}
          | {:error, :not_found | term()}
  def get(job_id)
      when is_binary(job_id) do
    statement = """
    SELECT *
    FROM ONLY type::record($table, $id);
    """

    params = %{
      "table" => @table,
      "id" => job_id
    }

    with {:ok, response} <-
           Surreal.query(
             statement,
             params
           ),
         {:ok, result} <-
           extract_result(response) do
      case result do
        nil ->
          {:error, :not_found}

        [] ->
          {:error, :not_found}

        record
        when is_map(record) ->
          deserialize(record)

        [record]
        when is_map(record) ->
          deserialize(record)

        other ->
          {:error,
           {
             :unexpected_job_result,
             other
           }}
      end
    end
  end

  def get(job_id) do
    {:error,
     {
       :invalid_job_id,
       job_id
     }}
  end

  # ------------------------------------------------------------
  # Conversation history
  # ------------------------------------------------------------

  def list_by_conversation(user_id, conversation_id, limit) do
    statement = """
    SELECT * FROM job
    WHERE user_id = $user_id AND conversation_id = $conversation_id
    ORDER BY created_at ASC
    LIMIT $limit;
    """

    with {:ok, response} <-
           Surreal.query(statement, %{
             "user_id" => user_id,
             "conversation_id" => conversation_id,
             "limit" => limit
           }),
         {:ok, result} <- extract_result(response) do
      rows = if is_list(result), do: result, else: []

      # One row per job: a read racing concurrent conflicting writes has been
      # seen returning the same record twice, so keep the first of each id.
      rows
      |> Enum.uniq_by(&Map.get(&1, "id"))
      |> Enum.reduce_while({:ok, []}, fn row, {:ok, acc} ->
        case deserialize(row) do
          {:ok, job} -> {:cont, {:ok, [job | acc]}}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)
      |> case do
        {:ok, jobs} -> {:ok, Enum.reverse(jobs)}
        error -> error
      end
    end
  end

  # ------------------------------------------------------------
  # Update
  # ------------------------------------------------------------

  @spec update(Job.t()) ::
          {:ok, Job.t()}
          | {:error, term()}
  def update(%Job{} = job) do
    statement = """
    UPDATE type::record($table, $id)
    CONTENT $data
    WHERE (workflow_contract ?? NULL) = $workflow_contract
      AND (workflow_contract_hash ?? NULL) = $workflow_contract_hash
    RETURN AFTER;
    """

    params = %{
      "table" => @table,
      "id" => job.id,
      "data" => serialize(job),
      "workflow_contract" => job.workflow_contract,
      "workflow_contract_hash" => job.workflow_contract_hash
    }

    with {:ok, response} <-
           Surreal.query(
             statement,
             params
           ),
         {:ok, record} <-
           extract_single_result(response),
         {:ok, stored_job} <-
           deserialize(record) do
      {:ok, stored_job}
    end
  end

  @doc """
  Atomically cancels the job only while it is still in `expected_status` with
  the same attempt, so a completion or claim that lands first wins. Returns
  `{:ok, nil}` when the job had already moved on.
  """
  def cancel_if_current(%Job{} = cancelled, expected_status)
      when expected_status in ["pending", "processing"] do
    statement = """
    UPDATE type::record($table, $id)
    SET status = "cancelled", error = $error, completed_at = $completed_at,
      lease_expires_at = $cleared_lease
    WHERE status = $expected_status AND attempts = $attempts
    RETURN AFTER;
    """

    params = %{
      "table" => @table,
      "id" => cancelled.id,
      "error" => cancelled.error,
      "completed_at" => encode_datetime(cancelled.completed_at),
      "expected_status" => expected_status,
      "attempts" => cancelled.attempts,
      "cleared_lease" => nil
    }

    with {:ok, response} <- Surreal.query(statement, params),
         {:ok, result} <- extract_result(response) do
      case result do
        nil -> {:ok, nil}
        [] -> {:ok, nil}
        [record] -> deserialize(record)
        record when is_map(record) -> deserialize(record)
        _ -> {:error, :invalid_cancel_store_response}
      end
    end
  end

  @doc "Atomically stores completion only while the original attempt is processing."
  def complete_if_processing(%Job{} = job) do
    statement = """
    UPDATE type::record($table, $id) CONTENT $data
    WHERE status = "processing" AND attempts = $attempts
      AND (workflow_contract ?? NULL) = $workflow_contract
      AND (workflow_contract_hash ?? NULL) = $workflow_contract_hash
    RETURN AFTER;
    """

    params = %{
      "table" => @table,
      "id" => job.id,
      "data" => serialize(job),
      "attempts" => job.attempts,
      "workflow_contract" => job.workflow_contract,
      "workflow_contract_hash" => job.workflow_contract_hash
    }

    with {:ok, response} <- Surreal.query(statement, params),
         {:ok, result} <- extract_result(response) do
      case result do
        nil -> {:ok, nil}
        [] -> {:ok, nil}
        [record] -> deserialize(record)
        record when is_map(record) -> deserialize(record)
        _ -> {:error, :invalid_completion_store_response}
      end
    end
  end

  @doc "Atomically resolves the same waiting approval, preserving concurrent terminal outcomes."
  def complete_if_waiting_approval(%Job{} = job) do
    statement = """
    UPDATE type::record($table, $id) CONTENT $data
    WHERE status = "waiting_approval" AND attempts = $attempts
      AND proposed_tool = $proposal
      AND (workflow_contract ?? NULL) = $workflow_contract
      AND (workflow_contract_hash ?? NULL) = $workflow_contract_hash
    RETURN AFTER;
    """

    params = %{
      "table" => @table,
      "id" => job.id,
      "data" => serialize(job),
      "attempts" => job.attempts,
      "proposal" => job.proposed_tool,
      "workflow_contract" => job.workflow_contract,
      "workflow_contract_hash" => job.workflow_contract_hash
    }

    with {:ok, response} <- Surreal.query(statement, params),
         {:ok, result} <- extract_result(response) do
      case result do
        nil -> {:ok, nil}
        [] -> {:ok, nil}
        [record] -> deserialize(record)
        record when is_map(record) -> deserialize(record)
        _ -> {:error, :invalid_approval_store_response}
      end
    end
  end

  # ------------------------------------------------------------
  # Serialization
  # ------------------------------------------------------------

  @doc "Replaces a waiting proposal only while its previous full binding is unchanged."
  def continue_if_waiting_approval(%Job{} = previous, %Job{} = next) do
    statement = """
    UPDATE type::record($table, $id) CONTENT $data
    WHERE status = "waiting_approval" AND attempts = $attempts
      AND proposed_tool = $proposal
      AND (workflow_contract ?? NULL) = $workflow_contract
      AND (workflow_contract_hash ?? NULL) = $workflow_contract_hash
    RETURN AFTER;
    """

    params = %{
      "table" => @table,
      "id" => previous.id,
      "data" => serialize(next),
      "attempts" => previous.attempts,
      "proposal" => previous.proposed_tool,
      "workflow_contract" => next.workflow_contract,
      "workflow_contract_hash" => next.workflow_contract_hash
    }

    with {:ok, response} <- Surreal.query(statement, params),
         {:ok, result} <- extract_result(response) do
      case result do
        nil -> {:ok, nil}
        [] -> {:ok, nil}
        [record] -> deserialize(record)
        record when is_map(record) -> deserialize(record)
        _ -> {:error, :invalid_approval_store_response}
      end
    end
  end

  defp serialize(%Job{} = job) do
    %{
      "job_id" => job.id,
      "user_id" => job.user_id,
      "conversation_id" => job.conversation_id,
      "message" => job.message,
      "submission_id" => job.submission_id,
      "workflow_contract" => job.workflow_contract,
      "workflow_contract_hash" => job.workflow_contract_hash,
      "status" => job.status,
      "attempts" => job.attempts,
      "created_at" => encode_datetime(job.created_at),
      "claimed_at" => encode_datetime(job.claimed_at),
      "lease_expires_at" => encode_datetime(job.lease_expires_at),
      "completed_at" => encode_datetime(job.completed_at),
      "selected_agent" => job.selected_agent,
      "proposed_tool" => job.proposed_tool,
      "result" => job.result,
      "error" => job.error,
      "notification_status" => job.notification_status
    }
  end

  # ------------------------------------------------------------
  # Deserialization
  # ------------------------------------------------------------

  defp deserialize(record)
       when is_map(record) do
    with :ok <-
           WorkflowContract.validate_binding(
             record["workflow_contract"],
             record["workflow_contract_hash"]
           ),
         {:ok, created_at} <-
           decode_datetime(
             Map.get(
               record,
               "created_at"
             )
           ),
         {:ok, claimed_at} <-
           decode_datetime(
             Map.get(
               record,
               "claimed_at"
             )
           ),
         {:ok, lease_expires_at} <-
           decode_datetime(
             Map.get(
               record,
               "lease_expires_at"
             )
           ),
         {:ok, completed_at} <-
           decode_datetime(
             Map.get(
               record,
               "completed_at"
             )
           ) do
      {:ok,
       %Job{
         id:
           Map.fetch!(
             record,
             "job_id"
           ),
         user_id:
           Map.fetch!(
             record,
             "user_id"
           ),
         conversation_id:
           Map.get(
             record,
             "conversation_id"
           ),
         message:
           Map.fetch!(
             record,
             "message"
           ),
         submission_id: Map.get(record, "submission_id"),
         workflow_contract: record["workflow_contract"],
         workflow_contract_hash: record["workflow_contract_hash"],
         status:
           Map.fetch!(
             record,
             "status"
           ),
         attempts:
           Map.get(
             record,
             "attempts",
             0
           ),
         created_at: created_at,
         claimed_at: claimed_at,
         lease_expires_at: lease_expires_at,
         completed_at: completed_at,
         selected_agent:
           Map.get(
             record,
             "selected_agent"
           ),
         proposed_tool:
           Map.get(
             record,
             "proposed_tool"
           ),
         result:
           Map.get(
             record,
             "result"
           ),
         error:
           Map.get(
             record,
             "error"
           ),
         notification_status:
           Map.get(
             record,
             "notification_status",
             "not_required"
           )
       }}
    end
  rescue
    error ->
      {:error,
       {
         :invalid_job_record,
         error
       }}
  end

  # ------------------------------------------------------------
  # Surreal response helpers
  # ------------------------------------------------------------

  defp extract_result([
         %{
           "result" => result,
           "status" => "OK"
         }
         | _
       ]) do
    {:ok, result}
  end

  defp extract_result(response) do
    {:error,
     {
       :unexpected_surreal_response,
       response
     }}
  end

  defp extract_single_result(response) do
    with {:ok, result} <-
           extract_result(response) do
      case result do
        record
        when is_map(record) ->
          {:ok, record}

        [record]
        when is_map(record) ->
          {:ok, record}

        nil ->
          {:error, :not_found}

        [] ->
          {:error, :not_found}

        other ->
          {:error,
           {
             :unexpected_single_result,
             other
           }}
      end
    end
  end

  # ------------------------------------------------------------
  # Datetime helpers
  # ------------------------------------------------------------

  defp encode_datetime(nil),
    do: nil

  defp encode_datetime(%DateTime{} = datetime) do
    datetime
  end

  defp decode_datetime(nil),
    do: {:ok, nil}

  defp decode_datetime(%DateTime{} = datetime) do
    {:ok, datetime}
  end

  defp decode_datetime(value)
       when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} ->
        {:ok, datetime}

      {:error, reason} ->
        {:error,
         {
           :invalid_datetime,
           value,
           reason
         }}
    end
  end
end
