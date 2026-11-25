# Agentic Backend

Phoenix/Elixir API for the Agentic Developer Hub and ITSM platform. It owns authentication, chats, durable jobs, and the browser-facing approval lifecycle, with application data stored in SurrealDB.

> **Project status:** SRS 1.8 MVP candidate. The durable product path is implemented, but MVP v1.0 is not declared until the cross-repository release gate has current live and browser evidence.

## Features

- Registration, email verification, login, password reset, session restoration, and session revocation.
- Account controls: end other active sessions while keeping this one, and choose whether new completed tasks send automatic email. [API and notification scope](docs/account-controls.md).
- User-owned chats, history, and durable AI jobs. Chats support owner-scoped rename/pin, pinned-first lists and automatic titles from the first saved request. Explicit names are preserved; uncertain metadata writes return an error and require readback.
- Cited answers: an assistant history turn carries `references`, the citations of the reference passages its model was given (at most 10, no passage text). Only well-formed citations whose locator matches their own dataset, chunk and version are kept.
- Optional reviewed workflow contracts bind requested operations and targets to the same durable submission, so incomplete plans can be rejected before tool dispatch.
- Queue dispatch with leases, heartbeats, validated completion callbacks, and stale-attempt protection.
- Approve or reject the exact persisted job proposal, with structured results and explicit failure, denial, and unknown-outcome states.
- Cancel a pending or running job: the owner's cancel takes effect only while the job is still in the status that was read, so a completion that lands first wins. A job waiting for approval is refused with `job_waiting_approval`; approve or reject it instead.
- Owner feedback on a task's result (a critique, optionally with the correct result), saved once per submission identity for review with a copy of the request, task status, route, proposal and answer it describes. Feedback never changes the task, its approval, tool policy or a model.
- A reviewer queue for that feedback: administrators (`AUTH_ADMIN_EMAILS`) list pending feedback oldest first and record one decision per record — `accepted` or `dismissed`, with a reason. Repeating the same decision returns it, a different one is a conflict, and a decision never changes the task, its approval, permissions or weights.
- Accepted corrections as training data: the owner previews, then saves, the corrections a reviewer accepted on their own tasks as the next version of their "Accepted corrections" training dataset. Only accepted corrections cross to the AI service; saving goes through training admission and never starts a run.
- Authenticated WebSocket status updates for the browser and bounded progress events from the AI runtime, with REST recovery after reconnect.
- A durable account → Jira ticket workflow with separately bound approvals, verified provider results, and completion notifications through the existing mail outbox.
- Authenticated model/harness/dataset commands proxied to the AI service; ownership comes from the session and mutations require CSRF.
- Authenticated extension catalogs use the signed-in session as the owner boundary; model credentials and machine paths are not returned to the browser.
- Backend/AI health and integration status endpoints.
- Local development mail, Brevo HTTPS API or Gmail OAuth2 delivery, plus a durable mail outbox.
- Encrypted temporary account credentials and versioned JSON contracts between services.
- One-time temporary password hand-over: a new account's mailbox does not exist yet, so the owner of the approved request reveals its temporary password once inside Janus after confirming their own password ([API and refusals](docs/account-controls.md#temporary-password-hand-over)).

## How the repositories fit together

![How one request travels through Janus: browser, Phoenix, the Lua gateway, hub routing, a specialist, the trusted guard, your approval, the MCP tool, the verified result and the answer](https://raw.githubusercontent.com/Xenosians/agenticAI/main/docs/assets/request-flow.svg)

```text
agenticFrontend (Nim/Karax browser)
    -> agenticBackend / itsm_backend (this API)
        -> SurrealDB (application persistence)
        -> agenticaiPersonal / itsm-agent (inference and guarded tools)
```

The browser calls Phoenix. Phoenix owns product state and derives user identity from its session. The AI runtime owns model execution, tool policy, and exact-action approval safety. External provider credentials and execution authority stay server-side.

The animation is generated in the AI repository, which also holds the [roadmap](https://github.com/Xenosians/agenticAI#roadmap).

## Stack

Elixir `~> 1.17`, Phoenix `~> 1.8.13`, Bandit, Req, Swoosh, and SurrealDB. Docker Compose is provided for a local SurrealDB service; the API and AI services run separately.

## Local setup

Install a compatible Elixir/Erlang environment and provide a running SurrealDB instance. Run commands from this repository.

```bash
mix deps.get
cp .env.example .env
```

Fill the required values in `.env` and export them into the shell, for example using direnv with the supplied `.envrc`. Phoenix reads environment variables; it does not load `.env` itself. Remove unused blank optional overrides rather than exporting them as empty values.

Use [.env.example](.env.example) and [runtime configuration](config/runtime.exs) for the full configuration. The main groups are:

| Settings | Purpose |
| --- | --- |
| `SURREALDB_*` | Database URL, namespace, database, and credentials |
| `ITSM_INTERNAL_JOB_TOKEN` | Same private token as the AI runtime |
| `AI_SERVICE_URL` | AI origin; development default is `http://127.0.0.1:8000` |
| `CREDENTIAL_ENCRYPTION_KEY_B64` | Persistent encryption key: exactly 32 random bytes, base64 encoded |
| `APP_FRONTEND_URL`, `CORS_ALLOWED_ORIGINS` | Frontend origin and browser access policy |
| `AUTH_COOKIE_*` | Cookie policy appropriate to the deployment |
| `MAILER_MODE` | `local` for development, or configured `brevo_api` / `gmail_api` |
| `TASK_COMPLETION_MAIL_ENABLED` | Successful-job completion mail (default `true`; set `false` to disable); approval/failure/reconciliation notices, authentication mail and approved `notify_user` requests remain independent |

For the included database container, populate the additional variables required by [docker-compose.yaml](docker-compose.yaml), then run:

```bash
docker compose up -d surrealdb
```

Initialize the application schema before starting Phoenix:

```bash
mix itsm.schema.ensure
mix phx.server
```

Development defaults to `http://127.0.0.1:4000`. Health is available at `/api/health`; local development mail is at `/dev/mailbox`. Start the AI runtime separately for chat execution and model/dataset management. Production also requires endpoint and secret settings from the runtime configuration.

## API and contracts

| Surface | Routes |
| --- | --- |
| Identity and sessions | `/api/v1/auth/*` |
| Chats | `/api/v1/chats` (all; with `limit`/`cursor`/`q`: one page, pinned then newest, `next_cursor`), `/api/v1/chats/search`, `PATCH /api/v1/chats/:id` (title/pinned), `/api/v1/chats/:id/history` |
| Job creation | `POST /api/v1/jobs` |
| Current job/history reads and decisions | `/api/v2/jobs/:id`, `/api/v2/jobs/:id/approve`, `/api/v2/jobs/:id/reject`, `/api/v2/jobs/:id/cancel`, `/api/v2/chats/:id/history` |
| One-time temporary password reveal (owner, password confirmation, CSRF) | `POST /api/v2/jobs/:job_id/credentials/:credential_id/reveal` |
| Account preferences (completion mail, theme, accent) | `GET/PUT /api/v1/auth/preferences` |
| Feedback on a task's result | `POST /api/v1/jobs/:id/feedback`, `GET /api/v1/feedback` |
| Feedback review (administrators) | `GET /api/v1/feedback/review[?status=all]`, `POST /api/v1/feedback/:id/review` |
| User extensions (models, datasets, skills, tool switches, Lua row transforms; the owner always comes from the session) | `GET/POST /api/v1/extensions` |
| Lua extension records: registration, review, activation, revocation, on/off and audit events | `GET/POST /api/v1/extensions/records`, `GET /api/v1/extensions/records/:id[/events]`, `POST /api/v1/extensions/records/:id/{review,activate,revoke,disable,enable}` |
| Integration status | `GET /api/v1/integrations` |
| Operations snapshot and the read-only Proxmox overview | `GET /api/v1/operations`, `GET /api/v1/proxmox/overview` |
| Proxmox backups and physical-disk health (read-only) | `GET /api/v1/proxmox/health` |
| Learning readiness and candidate SFT runs (never serving or promotion) | `GET /api/v1/learning`, `POST /api/v1/learning/preflight`, `GET/POST /api/v1/learning/runs`, `POST /api/v1/learning/runs/:id/cancel` |
| The owner's accepted corrections as training data (preview, then save a dataset version; never starts a run) | `GET/POST /api/v1/learning/corrections` |
| Saved workflows (each run is one durable job) | `GET/POST /api/v1/workflows`, `GET/PUT/DELETE /api/v1/workflows/:id`, `GET/POST /api/v1/workflows/:id/runs` |
| Desired topologies and advisory drift (read-only) | `GET/POST /api/v1/topologies`, `GET/PUT/DELETE /api/v1/topologies/:id`, `POST /api/v1/topologies/:id/drift` |
| PCB netlist inspection (no actuation) | `POST /api/v1/engineering/netlist` |
| Internal AI protocol | `/api/internal/v1/*` |

The current v2 public job contract includes `pending`, `processing`, `waiting_approval`, `completed`, `failed`, `denied`, and `outcome_unknown`. Legacy v1 routes remain available. See the [v1 contract guide](contracts/v1/readme.md) and [v2 schemas](contracts/v2) before changing shared payloads. An optional [requested workflow contract](docs/requested-workflow.md) records explicitly reviewed steps; its server-computed digest remains bound to submission identity, history, queue dispatch and approvals.

Approval decisions require the authenticated owner and browser CSRF protection.
Human rejection appears as `denied` with an explicit user-rejection explanation
and a persisted `approval_execution.execution_status` of `rejected`; legacy v1
projects that job to `failed`. The AI atomically decides between rejecting a
pending proposal and executing it. Rejection cannot cancel an action that has
already started: Phoenix records the returned execution outcome instead.
Unclear decision delivery becomes `outcome_unknown`, and terminal decisions
cannot be submitted again. Approval persistence compares the original attempt
and proposal so a late response cannot overwrite another terminal outcome.
Internal decision requests authenticate to the AI and disable automatic retries.

## Tests and checks

With the database reachable and the required environment loaded:

```bash
mix test
mix precommit
```

Tests initialize schema in a separate database: `SURREALDB_DATABASE` plus `_test`, or `SURREALDB_TEST_DATABASE`. It must differ from the development database, and the configured account needs permission to create the test database and schema. Test setup does not copy production records. `mix precommit` also compiles with warnings as errors, checks dependencies, and formats source files.

## Current boundaries

- The queue worker keeps up to `QUEUE_WORKER_MAX_PARALLEL_JOBS` jobs in flight (1 by default, at most 2), one per chat, so a chat's turns stay in order. It is one process, not a distributed worker platform.
- WebSocket updates are notifications; authenticated REST reads and durable storage remain authoritative. Unknown execution outcomes require reconciliation instead of automatic mutation retries.
- Ownership/session checks are implemented; broad enterprise RBAC/ABAC remains incomplete.
- Model and dataset extensions are implemented in the AI service. They do not replace SurrealDB or grant new tool authority.
- Phoenix persists owner-scoped Lua extension records (registration, review, activation, revocation, an on/off switch and audit events), but not plugin source bytes; a record grants no permission and executes nothing, and AI dispatch does not yet read it.
- Reference retrieval currently uses local full-text search. n8n/workflow support is manifest validation only, with no runner or webhook registration.
- User model/dataset selection leaves the networking specialist's existing model and context unchanged.
- Provider availability and real email delivery depend on deployment configuration. There is no unified deployment command for all three repositories.
- A Brevo delivery call makes one request per attempt. The outbox retries only failures that provably sent nothing (connection refused, DNS, an unopened SMTP session) and explicit temporary rejections; lost acknowledgements, uncertain sends and expired processing claims require reconciliation and are never automatically resent. `sent` means provider acceptance, not confirmed inbox delivery. A `sent` record keeps the accepting `transport` and, when the transport returns one, its `provider_message_id`, so the final outcome can be reconciled in the provider's event log.
- Brevo acceptance requires a nonempty string `messageId`. A 2xx response with a missing or malformed receipt is quarantined as `outcome_unknown`, without automatic resend. Reserved `.test` and `.invalid` recipients cannot be dispatched through public Brevo or Gmail; configured mailbox-lab SMTP routing and in-process local mail remain available.

## Source references

- [Routes](lib/itsm_backend_web/router.ex)
- [Runtime configuration](config/runtime.exs)
- [Database schema](priv/surreal/schema.surql)
- [Job lifecycle and worker](lib/itsm_backend/jobs)
- [Browser and AI WebSocket protocol](docs/job-websocket.md)
- [Dependent approval validation](lib/itsm_backend/jobs/workflow_continuation.ex)
- [Extension proxy](lib/itsm_backend_web/controllers/extension_controller.ex)
