# Developing Janus: the backend (Phoenix)

This guide is for people who continue Janus's backend (`agenticBackend/itsm_backend`). The backend owns who you
are, your chats, durable jobs, approvals and every owner-scoped record. The browser talks only to it; it talks to
the AI service with an internal token. Companion guides:

- AI service: `agenticaiPersonal/itsm-agent/docs/development/README.md`
- Frontend: `agenticFrontend/docs/development/README.md`

Placeholders: `<owner-id>`, `<host>`, `<token>`. Never put real hosts, accounts or secrets into code, tests or docs.

## Contents

1. [Set up and run](#1-set-up-and-run)
2. [Where things live](#2-where-things-live)
3. [Rules every endpoint follows](#3-rules-every-endpoint-follows)
4. [Walkthrough: add an owner-scoped resource](#4-walkthrough-add-an-owner-scoped-resource)
5. [Walkthrough: call the AI service](#5-walkthrough-call-the-ai-service)
6. [Testing](#6-testing)
7. [Conventions](#7-conventions)

## 1. Set up and run

```bash
mix deps.get
cp .env.example .env              # fill in; Phoenix reads the environment, not the file
docker compose up -d surrealdb    # or any reachable SurrealDB
mix itsm.schema.ensure            # applies priv/surreal/schema.surql explicitly
mix phx.server                    # http://127.0.0.1:4000, health at /api/health
```

Tests use their own database (`SURREALDB_DATABASE` plus `_test`, or `SURREALDB_TEST_DATABASE`) and never copy
production records:

```bash
mix test test/itsm_backend_web/controllers/topology_controller_test.exs
mix precommit        # the gate: warnings as errors, unused deps, format, the whole suite
```

## 2. Where things live

| Path | What it holds |
| --- | --- |
| `lib/itsm_backend_web/router.ex` | Every route: `/api/v1/...` for the browser, `/api/internal/v1/...` for the AI service |
| `lib/itsm_backend_web/controllers/` | One controller per resource; each declares its request contract |
| `lib/itsm_backend_web/auth_request.ex` | `require_authenticated/2`: session or bearer token, owner, CSRF |
| `lib/itsm_backend_web/request_contract.ex` | `request_contract/2`: the body keys an action requires or allows |
| `lib/itsm_backend/<resource>.ex` | The domain module: validation, ownership, versions |
| `lib/itsm_backend/<resource>/surreal_store.ex` | Storage: parameterised SurrealQL, read-back checks |
| `priv/surreal/schema.surql` | Tables and indexes, applied with `mix itsm.schema.ensure` |
| `lib/itsm_backend/jobs*` | Durable jobs, the queue worker, approvals, the completion contract |
| `contracts/` | Versioned JSON contracts shared with the AI service |
| `test/support/` | `AuthTestSupport`, `ConnCase`, probe servers that stand in for the AI service |

## 3. Rules every endpoint follows

1. **The owner comes from the session, never from the request.** Controllers pass `ctx.user` to the domain
   module; a body field named `owner` is ignored or refused.
2. **Another owner's record looks exactly like a missing one** (`404 <resource>_not_found`), so ids cannot be
   probed.
3. **Every change needs CSRF** for cookie sessions: `AuthRequest.require_authenticated(conn, csrf: true)`.
4. **Declare the body.** `request_contract(:create, required_body: [...])` documents and enforces the keys; the
   API contract test lists every route's contract.
5. **Read back what you wrote.** A store compares the stored record with what it meant to write; a mismatch is
   `*_write_outcome_unknown`, never success.
6. **Errors are stable codes plus plain words** (`PublicError`); never stack traces, hosts or tokens.

## 4. Walkthrough: add an owner-scoped resource

The model to copy is **saved topologies** (`/api/v1/topologies`): a small, complete resource with versions,
ownership, validation and a call to the AI service. A new resource touches five places.

### 4.1 Routes (`lib/itsm_backend_web/router.ex`)

```elixir
scope "/api", ItsmBackendWeb do
  pipe_through :api

  get "/v1/topologies", TopologyController, :index
  post "/v1/topologies", TopologyController, :create
  get "/v1/topologies/:id", TopologyController, :show
  put "/v1/topologies/:id", TopologyController, :update
  delete "/v1/topologies/:id", TopologyController, :delete
  post "/v1/topologies/:id/drift", TopologyController, :drift
end
```

### 4.2 The controller declares its contract and authenticates every action

```elixir
defmodule ItsmBackendWeb.TopologyController do
  @moduledoc """
  Saved topologies and their drift checks for the signed-in owner (FR-093).
  Every change and check needs CSRF for cookie sessions; another owner's
  topology is reported exactly like a missing one.
  """
  use ItsmBackendWeb, :controller
  use ItsmBackendWeb.RequestContract

  alias ItsmBackend.{Engineering, Topologies}
  alias ItsmBackendWeb.{AuthRequest, PublicError}

  request_contract(:index, [])
  request_contract(:create, required_body: ["name", "design", "layout"])
  request_contract(:update, required_body: ["name", "design", "layout", "base_version"])

  def index(conn, _params) do
    with {:ok, conn, ctx} <- AuthRequest.require_authenticated(conn) do
      case Topologies.list(ctx.user) do
        {:ok, topologies} -> json(conn, %{topologies: topologies})
        {:error, reason} -> unavailable(conn, reason)
      end
    else
      {:error, conn} -> conn
    end
  end

  def create(conn, params) do
    with {:ok, conn, ctx} <- AuthRequest.require_authenticated(conn, csrf: true) do
      respond(conn, Topologies.create(ctx.user, Map.take(params, ~w(name design layout))), :created)
    else
      {:error, conn} -> conn
    end
  end
```

Note `Map.take/2`: only the declared keys reach the domain module, so an extra `user_id` or `owner` in the body can
never choose the owner.

Map each domain error to one stable code and a sentence that says what to do:

```elixir
  defp respond(conn, {:ok, topology}, status),
    do: conn |> put_status(status) |> json(%{topology: topology})

  defp respond(conn, {:error, :not_found}, _status),
    do: PublicError.render(conn, :not_found, "topology_not_found", "This topology does not exist.")

  defp respond(conn, {:error, :version_conflict}, _status) do
    PublicError.render(conn, :conflict, "topology_version_conflict",
      "This topology changed since you opened it. Reload it before saving or checking.")
  end
```

### 4.3 The domain module owns validation and ownership

```elixir
# lib/itsm_backend/topologies.ex
@doc "One of the owner's topologies; another owner's is reported as missing."
def get(user, topology_id) do
  with true <- Regex.match?(@identity, to_string(topology_id)) || {:error, :not_found},
       {:ok, topology} when is_map(topology) <- SurrealStore.get(topology_id),
       true <- topology["user_id"] == user["user_id"] || {:error, :not_found},
       true <- is_nil(topology["archived_at"]) || {:error, :not_found} do
    {:ok, public(topology)}
  else
    {:ok, nil} -> {:error, :not_found}
    {:error, _} = error -> error
  end
end

def create(user, params) do
  with {:ok, input} <- validate(params) do
    now = now()
    topology = Map.merge(input, %{"topology_id" => random_id(), "user_id" => user["user_id"],
                                  "version" => 1, "created_at" => now, "updated_at" => now,
                                  "archived_at" => nil})
    with {:ok, stored} <- SurrealStore.create(topology), do: {:ok, public(stored)}
  end
end
```

`validate/1` bounds everything (sizes, counts, characters) and refuses credentials or personal data inside free
text before anything is stored. `public/1` decides which fields the browser sees.

### 4.4 The store writes with parameters and reads back

```elixir
# lib/itsm_backend/topologies/surreal_store.ex
def create(topology) do
  statement = "CREATE ONLY type::record($table, $id) CONTENT $topology RETURN AFTER;"

  with {:ok, results} <- Surreal.query(statement, %{"table" => @table, "id" => topology["topology_id"],
                                                    "topology" => Surreal.datetime_fields(topology, ~w(created_at updated_at archived_at))}),
       {:ok, record} when is_map(record) <- single(results),
       stored = normalize(record),
       true <- matches_fields?(stored, Map.take(topology, ~w(topology_id user_id version name design layout))) do
    {:ok, stored}
  else
    {:ok, nil} -> {:error, :topology_not_created}
    false -> {:error, :topology_write_outcome_unknown}
    error -> error
  end
end
```

Never build SurrealQL by string interpolation; always pass values as parameters.

### 4.5 The schema (`priv/surreal/schema.surql`)

```sql
DEFINE TABLE IF NOT EXISTS topology TYPE ANY SCHEMALESS PERMISSIONS NONE;
DEFINE INDEX IF NOT EXISTS topology_owner_updated ON topology FIELDS user_id, updated_at;
```

`PERMISSIONS NONE` means only the backend's own database account can read the table; the owner check lives in the
domain module. Apply with `mix itsm.schema.ensure`.

## 5. Walkthrough: call the AI service

The backend calls the AI service only through `ItsmBackend.AIClient.Transport` (a dedicated Finch pool with
`connection: close`), so a late answer to a timed-out call can never be read as the answer to the next call.
Send the owner from the session and validate what comes back before forwarding it:

```elixir
# lib/itsm_backend/engineering.ex
def drift(owner, topology) when is_binary(owner) and owner != "" do
  body = %{"topology_id" => topology["topology_id"], "version" => topology["version"],
           "topology" => topology["design"]}

  with {:ok, report} <- forward(@drift_path, body, owner: owner),
       true <- PublicContract.valid_drift?(report, topology["topology_id"], topology["version"]) ||
                 {:error, :invalid_receipt} do
    {:ok, report}
  end
end
```

A report that does not match the request (another topology, another version) is never forwarded to the browser.

## 6. Testing

Controller tests sign in a real test identity and stand in for the AI service with a local probe server:

```elixir
defmodule ItsmBackendWeb.TopologyControllerTest do
  use ItsmBackendWeb.ConnCase, async: false
  alias ItsmBackendWeb.AuthTestSupport

  setup do
    %{owner: AuthTestSupport.authenticated_identity!()}
  end

  test "a saved topology is listed and read only by its owner", %{owner: owner} do
    other = AuthTestSupport.authenticated_identity!()
    saved = create(owner, "Lab stack")

    assert other |> bearer() |> get("/api/v1/topologies") |> json_response(200) == %{"topologies" => []}

    assert other
           |> bearer()
           |> get("/api/v1/topologies/#{saved["topology_id"]}")
           |> json_response(404)
           |> Map.get("error") == "topology_not_found"
  end

  defp bearer(identity), do: AuthTestSupport.bearer_conn(build_conn(), identity.auth.raw_token)
end
```

Every new resource needs at least these tests: the owner sees it and another owner gets `404`; invalid input is
refused before saving; a stale version is refused (`409`); a client-chosen owner never reaches the AI service.

Before you push: `mix precommit` must pass. Expected noise in its output: `[error]` lines from tests that inject
storage faults or AI failures on purpose.

## 7. Conventions

- A new field on a shared payload changes the contract in `contracts/` and the AI service in the same change.
  Channel messages (job progress) match exact payload sizes, so an unknown key is refused, not ignored.
- A new owner setting spans backend and frontend: defaults and validation in `Auth.Preferences`, the controller's
  `optional_body`, then the frontend parser, default, reset on sign-out and the settings control.
- Mail: never resend a send whose outcome is unclear; record it as unknown.
- Keep `docs/` for product documentation; agent notes and local audits stay outside the repository.
