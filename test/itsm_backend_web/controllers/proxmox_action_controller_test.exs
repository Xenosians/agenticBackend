defmodule ItsmBackendWeb.ProxmoxActionControllerTest do
  use ItsmBackendWeb.ConnCase, async: false

  alias ItsmBackendWeb.AuthTestSupport
  alias ItsmBackendWeb.ProxmoxActionTestClient

  @proposal %{
    "status" => "approval_required",
    "approval_id" => "a1b2c3d4",
    "tool" => "proxmox_guest_start",
    "action" => "start",
    "risk" => "medium",
    "node" => "hummingbird",
    "vmid" => 990,
    "type" => "lxc",
    "name" => "janus-lab",
    "approval_text" =>
      "Start LXC 990 (janus-lab) on Proxmox node hummingbird. It boots the guest. " <>
        "Janus waits for the Proxmox task and reads the guest back."
  }

  @executed %{
    "approval_id" => "a1b2c3d4",
    "protocol_status" => "processed",
    "execution_status" => "succeeded",
    "approval_status" => "approved",
    "replayed" => false,
    "result" => %{
      "ok" => true,
      "status" => "executed",
      "action" => "start",
      "node" => "hummingbird",
      "vmid" => 990,
      "type" => "lxc",
      "name" => "janus-lab",
      "expected_status" => "running",
      "observed_status" => "running",
      "upid" => "UPID:hummingbird:0001:0002:0003:vzstart:990:janus@pve!dashboard:",
      "task_exit_status" => "OK",
      "verification_ok" => true,
      "observed_at" => "2026-11-16T03:00:00+00:00"
    },
    "error" => nil
  }

  @deleted %{
    "approval_id" => "a1b2c3d4",
    "protocol_status" => "processed",
    "execution_status" => "succeeded",
    "approval_status" => "approved",
    "replayed" => false,
    "result" => %{
      "ok" => true,
      "status" => "executed",
      "node" => "hummingbird",
      "vmid" => 990,
      "type" => "lxc",
      "name" => "janus-lab",
      "deleted" => true,
      "changed" => true,
      "verification_ok" => true,
      "retry_safe" => false,
      "upid" => "UPID:hummingbird:0004:0005:0006:vzdestroy:990:janus@pve!dashboard:",
      "observed_at" => "2026-11-16T03:05:00+00:00"
    },
    "error" => nil
  }

  setup do
    keys = [
      :ai_client,
      :proxmox_test_propose,
      :proxmox_test_approve,
      :proxmox_test_reject,
      :proxmox_test_outcome,
      :proxmox_test_listener
    ]

    previous = Map.new(keys, &{&1, Application.get_env(:itsm_backend, &1)})
    Application.put_env(:itsm_backend, :ai_client, ProxmoxActionTestClient)
    Application.put_env(:itsm_backend, :proxmox_test_listener, self())
    Application.put_env(:itsm_backend, :proxmox_test_propose, {:ok, @proposal})
    Application.put_env(:itsm_backend, :proxmox_test_approve, {:ok, @executed})

    on_exit(fn ->
      Enum.each(previous, fn
        {key, nil} -> Application.delete_env(:itsm_backend, key)
        {key, value} -> Application.put_env(:itsm_backend, key, value)
      end)
    end)

    %{owner: AuthTestSupport.authenticated_identity!()}
  end

  test "actions require a signed-in account", %{conn: conn} do
    assert conn |> get("/api/v1/proxmox/actions") |> json_response(401)
    assert conn |> post("/api/v1/proxmox/actions", propose_body()) |> json_response(401)
  end

  test "a proposal records the exact target and waits for the owner's decision", %{owner: owner} do
    response =
      owner |> conn_for() |> post("/api/v1/proxmox/actions", propose_body()) |> json_response(201)

    assert_received {:proxmox_propose, user_id, "hummingbird", 990, "start", %{}}
    assert user_id == owner.user["user_id"]
    assert response["status"] == "waiting_approval"
    assert response["action"] == "start"

    assert {response["node"], response["vmid"], response["type"], response["name"]} ==
             {"hummingbird", 990, "lxc", "janus-lab"}

    assert response["approval_text"] == @proposal["approval_text"]
    refute Map.has_key?(response, "approval_id")
    refute_received {:ai_approval_decision, _, _, _}
  end

  test "the same submission is proposed once and returns the same action", %{owner: owner} do
    body = propose_body()
    first = owner |> conn_for() |> post("/api/v1/proxmox/actions", body) |> json_response(201)
    second = owner |> conn_for() |> post("/api/v1/proxmox/actions", body) |> json_response(200)

    assert first["action_id"] == second["action_id"]
    assert_received {:proxmox_propose, _, _, _, _, _}
    refute_received {:proxmox_propose, _, _, _, _, _}

    changed = Map.put(body, "action", "reboot")

    assert owner |> conn_for() |> post("/api/v1/proxmox/actions", changed) |> json_response(409) ==
             %{"error" => "proxmox_action_conflict"}
  end

  test "approving runs the action once and keeps its read-back receipt", %{owner: owner} do
    created =
      owner |> conn_for() |> post("/api/v1/proxmox/actions", propose_body()) |> json_response(201)

    approved =
      owner
      |> conn_for()
      |> post("/api/v1/proxmox/actions/#{created["action_id"]}/approve", %{})
      |> json_response(200)

    assert_received {:ai_approval_decision, :approve, "a1b2c3d4", nil}
    assert approved["status"] == "succeeded"
    assert approved["observed_status"] == "running"
    assert approved["verification_ok"] == true
    assert approved["upid"] =~ "UPID:hummingbird:"

    again =
      owner
      |> conn_for()
      |> post("/api/v1/proxmox/actions/#{created["action_id"]}/approve", %{})
      |> json_response(200)

    assert again["status"] == "succeeded"
    refute_received {:ai_approval_decision, :approve, _, _}

    [listed] =
      owner
      |> conn_for()
      |> get("/api/v1/proxmox/actions")
      |> json_response(200)
      |> Map.fetch!("actions")

    assert listed["action_id"] == created["action_id"]
    assert listed["status"] == "succeeded"
  end

  test "an action without a confirmed outcome is never retried", %{owner: owner} do
    Application.put_env(
      :itsm_backend,
      :proxmox_test_approve,
      {:error, {:request_failed, :timeout}}
    )

    created =
      owner |> conn_for() |> post("/api/v1/proxmox/actions", propose_body()) |> json_response(201)

    path = "/api/v1/proxmox/actions/#{created["action_id"]}/approve"

    first = owner |> conn_for() |> post(path, %{}) |> json_response(202)
    assert first["status"] == "outcome_unknown"
    assert_received {:ai_approval_decision, :approve, "a1b2c3d4", nil}

    second = owner |> conn_for() |> post(path, %{}) |> json_response(202)
    assert second["status"] == "outcome_unknown"
    refute_received {:ai_approval_decision, :approve, _, _}
  end

  # Live, 1 Dec 2026: an approved 0.6 GB image download took ~5.5 minutes; the approval call waits 300 s, so
  # the action stayed "outcome_unknown" although the AI finished and verified it. Listing the actions now
  # reads that durable outcome from the AI (a read that never runs anything) and records it.
  test "an unknown outcome is settled from the AI's durable record when the owner lists actions",
       %{owner: owner} do
    Application.put_env(
      :itsm_backend,
      :proxmox_test_approve,
      {:error, {:request_failed, :timeout}}
    )

    Application.put_env(
      :itsm_backend,
      :proxmox_test_outcome,
      {:ok, Map.put(@executed, "replayed", true)}
    )

    created =
      owner |> conn_for() |> post("/api/v1/proxmox/actions", propose_body()) |> json_response(201)

    path = "/api/v1/proxmox/actions/#{created["action_id"]}/approve"

    assert (owner |> conn_for() |> post(path, %{}) |> json_response(202))["status"] ==
             "outcome_unknown"

    assert_received {:ai_approval_decision, :approve, "a1b2c3d4", nil}

    [listed] =
      owner
      |> conn_for()
      |> get("/api/v1/proxmox/actions")
      |> json_response(200)
      |> Map.fetch!("actions")

    assert_received {:ai_approval_outcome, "a1b2c3d4"}
    assert listed["status"] == "succeeded"
    assert listed["verification_ok"] == true and listed["upid"] =~ "UPID:hummingbird:"
    assert listed["error"] == nil

    # Settled once: a later list does not ask again, and nothing was ever re-sent.
    [again] =
      owner
      |> conn_for()
      |> get("/api/v1/proxmox/actions")
      |> json_response(200)
      |> Map.fetch!("actions")

    assert again["status"] == "succeeded"
    refute_received {:ai_approval_outcome, _}
    refute_received {:ai_approval_decision, _, _, _}
  end

  test "an outcome the AI still cannot confirm stays unknown, and a failure is recorded as failed",
       %{owner: owner} do
    Application.put_env(
      :itsm_backend,
      :proxmox_test_approve,
      {:error, {:request_failed, :timeout}}
    )

    created =
      owner |> conn_for() |> post("/api/v1/proxmox/actions", propose_body()) |> json_response(201)

    owner |> conn_for() |> post("/api/v1/proxmox/actions/#{created["action_id"]}/approve", %{})
    assert_received {:ai_approval_decision, :approve, "a1b2c3d4", nil}

    unresolved = %{
      @executed
      | "execution_status" => "unresolved",
        "approval_status" => "executing",
        "result" => nil,
        "error" => "Approved action outcome is unresolved."
    }

    Application.put_env(:itsm_backend, :proxmox_test_outcome, {:ok, unresolved})

    [still] =
      owner
      |> conn_for()
      |> get("/api/v1/proxmox/actions")
      |> json_response(200)
      |> Map.fetch!("actions")

    assert still["status"] == "outcome_unknown"

    failed = %{
      @executed
      | "execution_status" => "failed",
        "approval_status" => "failed",
        "result" => %{
          "ok" => false,
          "status" => "failed",
          "error" => "Proxmox task ended with: no space"
        }
    }

    Application.put_env(:itsm_backend, :proxmox_test_outcome, {:ok, failed})

    [done] =
      owner
      |> conn_for()
      |> get("/api/v1/proxmox/actions")
      |> json_response(200)
      |> Map.fetch!("actions")

    assert done["status"] == "failed" and done["error"] =~ "no space"
    refute_received {:ai_approval_decision, :approve, _, _}
  end

  test "an unreachable AI leaves the unknown outcome as it is", %{owner: owner} do
    Application.put_env(
      :itsm_backend,
      :proxmox_test_approve,
      {:error, {:request_failed, :timeout}}
    )

    Application.put_env(
      :itsm_backend,
      :proxmox_test_outcome,
      {:error, {:request_failed, :econnrefused}}
    )

    created =
      owner |> conn_for() |> post("/api/v1/proxmox/actions", propose_body()) |> json_response(201)

    owner |> conn_for() |> post("/api/v1/proxmox/actions/#{created["action_id"]}/approve", %{})

    [listed] =
      owner
      |> conn_for()
      |> get("/api/v1/proxmox/actions")
      |> json_response(200)
      |> Map.fetch!("actions")

    assert listed["status"] == "outcome_unknown"
  end

  test "rejecting closes the proposal without running it", %{owner: owner} do
    Application.put_env(
      :itsm_backend,
      :proxmox_test_reject,
      {:ok,
       %{
         "approval_id" => "a1b2c3d4",
         "protocol_status" => "processed",
         "execution_status" => "rejected",
         "approval_status" => "rejected",
         "replayed" => false,
         "result" => nil,
         "error" => "Action rejected by the user. No tool was executed."
       }}
    )

    created =
      owner |> conn_for() |> post("/api/v1/proxmox/actions", propose_body()) |> json_response(201)

    rejected =
      owner
      |> conn_for()
      |> post("/api/v1/proxmox/actions/#{created["action_id"]}/reject", %{})
      |> json_response(200)

    assert rejected["status"] == "rejected"
    assert_received {:ai_approval_decision, :reject, "a1b2c3d4", nil}
    refute_received {:ai_approval_decision, :approve, _, _}

    assert owner
           |> conn_for()
           |> post("/api/v1/proxmox/actions/#{created["action_id"]}/approve", %{})
           |> json_response(409) == %{"error" => "proxmox_action_already_decided"}
  end

  test "another account cannot see or decide the owner's action", %{owner: owner} do
    created =
      owner |> conn_for() |> post("/api/v1/proxmox/actions", propose_body()) |> json_response(201)

    stranger = AuthTestSupport.authenticated_identity!()

    assert stranger
           |> conn_for()
           |> post("/api/v1/proxmox/actions/#{created["action_id"]}/approve", %{})
           |> json_response(404) == %{"error" => "proxmox_action_not_found"}

    refute_received {:ai_approval_decision, _, _, _}

    assert stranger |> conn_for() |> get("/api/v1/proxmox/actions") |> json_response(200) == %{
             "actions" => []
           }
  end

  test "a refused proposal says why and records nothing", %{owner: owner} do
    Application.put_env(
      :itsm_backend,
      :proxmox_test_propose,
      {:error,
       {:ai_service_error, 409,
        %{
          "detail" => %{
            "code" => "proxmox_action_refused",
            "message" => "LXC 990 (janus-lab) is already running."
          }
        }}}
    )

    response =
      owner |> conn_for() |> post("/api/v1/proxmox/actions", propose_body()) |> json_response(409)

    assert response == %{
             "error" => "proxmox_action_refused",
             "message" => "LXC 990 (janus-lab) is already running."
           }

    assert owner |> conn_for() |> get("/api/v1/proxmox/actions") |> json_response(200) == %{
             "actions" => []
           }
  end

  test "only an exact node, a valid VMID and a known action are accepted", %{owner: owner} do
    for change <- [
          %{"action" => "migrate"},
          %{"vmid" => "990"},
          %{"vmid" => 0},
          %{"node" => "../x"},
          %{"submission_id" => "not-a-uuid"}
        ] do
      body = Map.merge(propose_body(), change)

      assert owner |> conn_for() |> post("/api/v1/proxmox/actions", body) |> json_response(422) ==
               %{"error" => "invalid_proxmox_action"}
    end

    refute_received {:proxmox_propose, _, _, _, _, _}
  end

  test "a change carries its own values to the approval and waits like a power action", %{
    owner: owner
  } do
    Application.put_env(
      :itsm_backend,
      :proxmox_test_propose,
      {:ok,
       %{
         @proposal
         | "tool" => "proxmox_guest_set_options",
           "action" => "set_options",
           "approval_text" =>
             "Set LXC 990 (janus-lab) tags to 'db,prod' and start at boot on Proxmox node hummingbird."
       }}
    )

    body =
      Map.merge(propose_body(), %{
        "action" => "set_options",
        "tags" => "db, prod",
        "on_boot" => true
      })

    response = owner |> conn_for() |> post("/api/v1/proxmox/actions", body) |> json_response(201)

    assert_received {:proxmox_propose, _, "hummingbird", 990, "set_options",
                     %{"tags" => "db, prod", "on_boot" => true}}

    assert response["status"] == "waiting_approval"
    assert response["action"] == "set_options"
    assert response["destructive"] == false
  end

  test "a destructive change needs the owner's typed guest name before anything is sent", %{
    owner: owner
  } do
    Application.put_env(
      :itsm_backend,
      :proxmox_test_propose,
      {:ok,
       %{
         @proposal
         | "tool" => "proxmox_guest_delete",
           "action" => "delete",
           "approval_text" => "Delete LXC 990 (janus-lab) on Proxmox node hummingbird."
       }}
    )

    Application.put_env(:itsm_backend, :proxmox_test_approve, {:ok, @deleted})

    created =
      owner
      |> conn_for()
      |> post("/api/v1/proxmox/actions", Map.merge(propose_body(), %{"action" => "delete"}))
      |> json_response(201)

    assert created["destructive"] == true
    path = "/api/v1/proxmox/actions/#{created["action_id"]}/approve"

    assert owner |> conn_for() |> post(path, %{}) |> json_response(409) ==
             %{"error" => "proxmox_confirmation_required"}

    assert owner
           |> conn_for()
           |> post(path, %{"confirm_name" => "something-else"})
           |> json_response(409) == %{"error" => "proxmox_confirmation_mismatch"}

    refute_received {:ai_approval_decision, _, _, _}

    approved =
      owner |> conn_for() |> post(path, %{"confirm_name" => "janus-lab"}) |> json_response(200)

    assert_received {:ai_approval_decision, :approve, "a1b2c3d4", "janus-lab"}
    assert approved["status"] == "succeeded"
    assert approved["verification_ok"] == true
  end

  test "a new guest takes the free VMID the AI prepared", %{owner: owner} do
    Application.put_env(
      :itsm_backend,
      :proxmox_test_propose,
      {:ok,
       Map.merge(@proposal, %{
         "tool" => "proxmox_guest_create",
         "action" => "create",
         "vmid" => 992,
         "new_vmid" => 992,
         "name" => "lab-2",
         "approval_text" =>
           "Create LXC 992 (lab-2) on Proxmox node hummingbird. Janus asked Proxmox for the next free VMID."
       })}
    )

    body =
      Map.merge(propose_body(), %{
        "action" => "create",
        "vmid" => nil,
        "hostname" => "lab-2",
        "template" => "local:vztmpl/alpine-3.23-default_20260116_amd64.tar.xz",
        "cores" => 1,
        "memory_mib" => 128,
        "disk_gib" => 2,
        "storage" => "local-lvm"
      })

    response = owner |> conn_for() |> post("/api/v1/proxmox/actions", body) |> json_response(201)

    assert_received {:proxmox_propose, _, "hummingbird", nil, "create", %{"hostname" => "lab-2"}}
    assert response["vmid"] == 992
    assert response["new_vmid"] == 992
    assert response["status"] == "waiting_approval"
  end

  # 23 Nov 2026: the AI catalog had proxmox_database_create but the dashboard could not propose it.
  test "a database guest is proposed with only what the owner names and reports its health", %{
    owner: owner
  } do
    Application.put_env(
      :itsm_backend,
      :proxmox_test_propose,
      {:ok,
       Map.merge(@proposal, %{
         "tool" => "proxmox_database_create",
         "action" => "database_create",
         "vmid" => 993,
         "new_vmid" => 993,
         "type" => nil,
         "name" => "db-orders",
         "approval_text" =>
           "Create database guest db-orders (LXC 993) on Proxmox node hummingbird from the official image."
       })}
    )

    Application.put_env(
      :itsm_backend,
      :proxmox_test_approve,
      {:ok,
       put_in(@executed, ["result"], %{
         "ok" => true,
         "status" => "executed",
         "node" => "hummingbird",
         "vmid" => 993,
         "type" => "lxc",
         "name" => "db-orders",
         "observed_status" => "running",
         "health" => "accepting_connections",
         "engine" => "postgresql",
         "address" => "10.77.0.21",
         "port" => 5432,
         "tags" => "janus-db,db-postgresql",
         "changed" => true,
         "retry_safe" => false,
         "verification_ok" => true,
         "observed_at" => "2026-11-23T05:00:00+00:00"
       })}
    )

    body =
      Map.merge(propose_body(), %{
        "action" => "database_create",
        "vmid" => nil,
        "engine" => "postgresql",
        "version" => "17-alpine",
        "hostname" => "db-orders"
      })

    created =
      owner |> conn_for() |> post("/api/v1/proxmox/actions", body) |> json_response(201)

    assert_received {:proxmox_propose, _, "hummingbird", nil, "database_create",
                     %{
                       "engine" => "postgresql",
                       "version" => "17-alpine",
                       "hostname" => "db-orders"
                     }}

    assert created["vmid"] == 993 and created["destructive"] == false

    approved =
      owner
      |> conn_for()
      |> post("/api/v1/proxmox/actions/#{created["action_id"]}/approve", %{})
      |> json_response(200)

    assert approved["status"] == "succeeded"
    assert approved["health"] == "accepting_connections"
    assert approved["address"] == "10.77.0.21" and approved["port"] == 5432

    # A plan or a password is never forwarded (only the action's own fields are), and a non-text
    # engine is refused outright.
    for {extra, submission} <- [
          {%{"plan" => %{"vmid" => 1}}, "6f1c2a4e-1b2c-4d3e-8f9a-0b1c2d3e4f61"},
          {%{"password" => String.duplicate("x", 30)}, "6f1c2a4e-1b2c-4d3e-8f9a-0b1c2d3e4f62"}
        ] do
      forwarded = Map.merge(body, Map.put(extra, "submission_id", submission))
      owner |> conn_for() |> post("/api/v1/proxmox/actions", forwarded) |> json_response(201)
      assert_received {:proxmox_propose, _, "hummingbird", nil, "database_create", params}
      assert Map.keys(params) |> Enum.sort() == ~w(engine hostname version)
    end

    refused =
      Map.merge(body, %{"engine" => 5, "submission_id" => "6f1c2a4e-1b2c-4d3e-8f9a-0b1c2d3e4f63"})

    assert owner |> conn_for() |> post("/api/v1/proxmox/actions", refused) |> json_response(422) ==
             %{"error" => "invalid_proxmox_action"}
  end

  # 1 Dec 2026 (context bridging): a hostname the owner leaves out is named by the AI's trusted policy
  # (db-<engine>-<major version>) and shown in the approval, so the dashboard forwards the proposal
  # without one instead of refusing it.
  test "a database guest may be proposed without a hostname", %{owner: owner} do
    Application.put_env(
      :itsm_backend,
      :proxmox_test_propose,
      {:ok,
       Map.merge(@proposal, %{
         "tool" => "proxmox_database_create",
         "action" => "database_create",
         "vmid" => 993,
         "new_vmid" => 993,
         "type" => nil,
         "name" => "db-postgresql-17",
         "approval_text" =>
           "Create database guest db-postgresql-17 (LXC 993) on Proxmox node hummingbird from the official image."
       })}
    )

    body =
      Map.merge(propose_body(), %{
        "action" => "database_create",
        "vmid" => nil,
        "engine" => "postgresql",
        "version" => "17-alpine",
        "submission_id" => "6f1c2a4e-1b2c-4d3e-8f9a-0b1c2d3e4f64"
      })

    created =
      owner |> conn_for() |> post("/api/v1/proxmox/actions", body) |> json_response(201)

    assert_received {:proxmox_propose, _, "hummingbird", nil, "database_create", params}
    assert params == %{"engine" => "postgresql", "version" => "17-alpine"}
    assert created["name"] == "db-postgresql-17"

    # The engine and the version stay required.
    for {missing, submission} <- [
          {"engine", "6f1c2a4e-1b2c-4d3e-8f9a-0b1c2d3e4f65"},
          {"version", "6f1c2a4e-1b2c-4d3e-8f9a-0b1c2d3e4f66"}
        ] do
      refused = body |> Map.delete(missing) |> Map.put("submission_id", submission)

      assert owner |> conn_for() |> post("/api/v1/proxmox/actions", refused) |> json_response(422) ==
               %{"error" => "invalid_proxmox_action"}
    end
  end

  # 1 Dec 2026 (owner: VM profiles from official images): the dashboard proposes a profile VM with only its
  # profile (the AI freezes VMID, name, address and plan) and an image download for the node itself.
  test "a profile VM is proposed with only its profile", %{owner: owner} do
    Application.put_env(
      :itsm_backend,
      :proxmox_test_propose,
      {:ok,
       Map.merge(@proposal, %{
         "tool" => "proxmox_vm_create",
         "action" => "vm_create",
         "vmid" => 101,
         "new_vmid" => 101,
         "type" => nil,
         "name" => "janus-network-dash",
         "approval_text" => "Create VM 101 (janus-network-dash) on Proxmox node hummingbird."
       })}
    )

    body =
      Map.merge(propose_body(), %{
        "action" => "vm_create",
        "vmid" => nil,
        "profile" => "network-dash",
        "plan" => %{"vmid" => 1},
        "address" => "10.77.0.120",
        "submission_id" => "6f1c2a4e-1b2c-4d3e-8f9a-0b1c2d3e4f71"
      })

    created =
      owner |> conn_for() |> post("/api/v1/proxmox/actions", body) |> json_response(201)

    assert_received {:proxmox_propose, _, "hummingbird", nil, "vm_create", params}
    assert params == %{"profile" => "network-dash"}
    assert created["vmid"] == 101 and created["name"] == "janus-network-dash"

    refused =
      body
      |> Map.delete("profile")
      |> Map.put("submission_id", "6f1c2a4e-1b2c-4d3e-8f9a-0b1c2d3e4f72")

    assert owner |> conn_for() |> post("/api/v1/proxmox/actions", refused) |> json_response(422) ==
             %{"error" => "invalid_proxmox_action"}
  end

  test "an image download is proposed for the node, never for a guest", %{owner: owner} do
    Application.put_env(
      :itsm_backend,
      :proxmox_test_propose,
      {:ok,
       Map.merge(@proposal, %{
         "tool" => "proxmox_image_download",
         "action" => "image_download",
         "risk" => "low",
         "vmid" => nil,
         "type" => nil,
         "name" => "opnsense-26.7",
         "approval_text" =>
           "Download the official Deciso (OPNsense) image OPNsense-26.7-dvd-amd64.iso."
       })}
    )

    body =
      Map.merge(propose_body(), %{
        "action" => "image_download",
        "vmid" => nil,
        "image" => "opnsense-26.7",
        "submission_id" => "6f1c2a4e-1b2c-4d3e-8f9a-0b1c2d3e4f73"
      })

    created =
      owner |> conn_for() |> post("/api/v1/proxmox/actions", body) |> json_response(201)

    assert_received {:proxmox_propose, _, "hummingbird", nil, "image_download",
                     %{"image" => "opnsense-26.7"}}

    assert created["vmid"] == nil and created["name"] == "opnsense-26.7"

    for {extra, submission} <- [
          {%{"vmid" => 990}, "6f1c2a4e-1b2c-4d3e-8f9a-0b1c2d3e4f74"},
          {%{"image" => nil}, "6f1c2a4e-1b2c-4d3e-8f9a-0b1c2d3e4f75"}
        ] do
      refused = Map.merge(body, Map.put(extra, "submission_id", submission))

      assert owner |> conn_for() |> post("/api/v1/proxmox/actions", refused) |> json_response(422) ==
               %{"error" => "invalid_proxmox_action"}
    end
  end

  defp propose_body do
    %{
      "node" => "hummingbird",
      "vmid" => 990,
      "action" => "start",
      "submission_id" => "6f1c2a4e-1b2c-4d3e-8f9a-0b1c2d3e4f5a"
    }
  end

  defp conn_for(identity),
    do: build_conn() |> AuthTestSupport.bearer_conn(identity.auth.raw_token)
end
