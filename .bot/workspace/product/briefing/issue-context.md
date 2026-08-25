# Issue #596: Decision sync — push outpost decisions to Mothership for cross-project visibility

| Field | Value |
|---|---|
| Repository | andresharpe/dotbot |
| State | OPEN |
| Labels | enhancement, NOW, GROW |
| Opened | 2026-07-06 |
| Comments | 0 |
| Declared dependencies | #544 (closed), #547 (closed), #98 (open, optional) |

Author: `aselim31`. Also referenced in the body: #95, #544, #547, #98.

## What Is Asked

Decision records created in an outpost never leave that outpost, so a high-impact decision made in
one project is invisible to everyone else on the fleet. The issue asks for a push path: the outpost
sends a decision to the Mothership (`POST /api/fleet/{instance_id}/decisions`), the Mothership stores
it, exposes an aggregated `GET /api/fleet/decisions` with filters (impact, status, outpost,
stakeholder), and routes it to the decision's stakeholders over the existing delivery channels. Sync
fires automatically for `impact: high` or when `stakeholders` is non-empty, and manually via
`dotbot decision sync --id <id>`.

A second half — appended to the body after the original write-up — asks for optimistic-concurrency
conflict handling: a `version` integer incremented on every edit, a `409 Conflict` carrying the
current server record when an incoming version is lower than the stored one, a UI diff with
keep-local / keep-server resolution, a `force: true` re-sync, and an audit log that retains both
sides of the conflict.

## Current Surface

### Decision records — local JSON files, two independent writer families

Decisions live as one JSON file per record under status-named directories:

- `src/ui/modules/DecisionAPI.psm1:21-23` — `Get-DecisionsBaseDir` → `<BotRoot>/workspace/decisions`
- `src/ui/modules/DecisionAPI.psm1:40-52` — `Find-DecisionFile` scans `proposed`, `accepted`, `deprecated`, `superseded`; file name is `<dec-id>-<slug>.json`
- `src/ui/modules/DecisionAPI.psm1:25-27` — IDs match `^dec-[a-f0-9]{8}$`

The canonical record shape is minted at `src/ui/modules/DecisionAPI.psm1:161-179`:

```powershell
$dec = [ordered]@{
    id ; title ; type ; status ; date ; context ; decision ; consequences
    alternatives_considered ; stakeholders ; related_task_ids ; related_decision_ids
    supersedes ; superseded_by ; tags ; impact ; deprecation_reason
}
```

There is **no `version` field** and no `updated_at` — `date` is simply overwritten with today's date
on every edit (`DecisionAPI.psm1:198` and `:267`). `impact` (`high|medium|low`, validated at `:128`
and `:136-138`) and `stakeholders` (`:145`, persisted at `:172`) — the two fields the auto-sync
trigger keys off — already exist and are carried on every record.

Writers on the local record, all whole-file overwrites with no concurrency control:

| Path | Location |
|---|---|
| `New-Decision` | `src/ui/modules/DecisionAPI.psm1:111-187` (write at `:184`) |
| `Update-Decision` | `src/ui/modules/DecisionAPI.psm1:191-229` (write at `:226`) |
| `Set-DecisionStatus` | `src/ui/modules/DecisionAPI.psm1:233-292` (write + move at `:288-289`) |
| MCP `decision_create` | `src/mcp/tools/decision-create/script.ps1:41-73` |
| MCP `decision_update` | `src/mcp/tools/decision-update/script.ps1:1-30`+ |
| MCP `decision_mark_accepted` / `_deprecated` / `_superseded` | `src/mcp/tools/decision-mark-*/script.ps1` |

The MCP tools do **not** call the HTTP API — `src/mcp/tools/decision-create/script.ps1:47-73` builds
the same hashtable and writes the file itself. Any `version` increment or sync hook has to land in
both families, or the two have to be factored onto a shared module first.

HTTP routes over these functions, in the PowerShell dashboard server:

- `src/ui/server.ps1:2695-2719` — `GET`/`POST /api/decisions`
- `src/ui/server.ps1:2721-2745` — `GET`/`PUT`/`PATCH /api/decisions/{id}`
- `src/ui/server.ps1:2747-2775` — `POST /api/decisions/{id}/status`

### The fleet layer — PowerShell, not C#

`src/ui/modules/FleetAPI.psm1` (370 lines) is the entire Mothership fleet layer. It is a file-backed
registry under `<ControlDir>/fleet/runtimes/*.json` plus an outbound command queue under
`<ControlDir>/fleet/commands/<runtime>/*.json`:

- `Register-FleetRuntime` — `FleetAPI.psm1:88-118`
- `Update-FleetRuntimeHeartbeat` — `:120-143` (auto-registers an unknown runtime, `:128-130`)
- `Unregister-FleetRuntime` — `:143-154`
- `Get-FleetRuntimes` — `:186-193`
- `Convert-FleetApiPathToRuntimePath` — `:195-213`
- `New-FleetRuntimeCommand` / `Get-PendingFleetCommands` / `Set-FleetCommandResult` / `Wait-FleetCommandResult` — `:247-326`
- `Invoke-FleetRuntimeProxy` (direct call, falling back to the command queue) — `:327-359`
- `Test-FleetControlPlaneAuth` — `:44-56`, shared-secret compare against the `X-Dotbot-Mothership-Key` header
- `Write-FleetJson` — `:76-86`, atomic temp-then-rename JSON write

Routed in `src/ui/server.ps1:851-959`: `/api/fleet/runtimes`, `.../register`, `.../{id}/heartbeat`,
`.../{id}/deregister`, `.../{id}/commands/{cmd}/result`, `.../{id}/proxy{apiPath}`. Control-plane
calls are exempted from the CSRF header check at `src/ui/server.ps1:808`.

Two facts here bear directly on the issue:

1. **`{instance_id}` in the requested URL already exists as `runtime_id`.**
   `src/runtime/Modules/Dotbot.Runtime/Private/ControlPlaneClient.psm1:77-78` sets
   `runtime_id = $instanceId`, where `$instanceId` is the workspace instance ID read from
   `<BotRoot>/.control/settings.json` (`:60-72`), minted idempotently under a named mutex by
   `Get-OrCreateWorkspaceInstanceId` at `src/runtime/Modules/Dotbot.Core/Dotbot.Core.psm1:210-254`.
   The requested route `/api/fleet/{instance_id}/decisions` therefore sits directly alongside
   `/api/fleet/runtimes/{runtime_id}/...` and keys off the same identifier.

2. **The proxy whitelist does not include decisions.** `Convert-FleetApiPathToRuntimePath`
   (`FleetAPI.psm1:195-213`) maps exactly eleven paths — info, state, state/poll, activity/tail,
   processes, process output/stop/kill/whisper, workflows installed/run/stop, tasks
   run-pending/stop-pending, control, whisper — and returns `$null` for anything else.
   `/api/decisions` is absent, so the Mothership cannot even *read* a remote outpost's decisions
   through the existing proxy today.

### The outpost client

`src/runtime/Modules/Dotbot.Runtime/Private/ControlPlaneClient.psm1` (254 lines) is the outpost half.
There is **no `MothershipClient.psm1`** in the tree — the file the issue names does not exist under
that name.

- `Get-ControlPlaneSettings` — `:12-52`
- `Get-RuntimeRegistrationPayload` — `:53-92`
- `Invoke-ControlPlaneRequest` — `:94-120`; a `GET`/`POST`-only HTTP client that stamps
  `X-Dotbot-Mothership-Key` from `control_plane.api_key` (`:105-107`). A sync call reuses this verbatim.
- `Start-ControlPlaneRegistration` — `:161-230`; registers, then runs a background heartbeat loop
  (`:181-230`) that posts a heartbeat every `heartbeat_seconds` and drains any commands the
  Mothership returned (`:190-195`). This is the existing outpost→Mothership push channel.
- `Stop-ControlPlaneRegistration` — `:231-246`

Settings, `content/settings/settings.default.json`:

```json
"mothership":    { "enabled": false, "server_url": "", "api_key": "", "channel": "teams",
                   "recipients": [], "project_name": "", "project_description": "",
                   "poll_interval_seconds": 30, "sync_tasks": true, "sync_questions": true },  // :84-95
"control_plane": { "enabled": false, "url": "", "api_key": "", "heartbeat_seconds": 5 }        // :96-101
```

`instance_id` is declared at `content/settings/settings.default.json:2` (default `null`).

Note the naming collision the issue walks into: **`mothership` and `control_plane` are two different
servers.** `mothership.server_url` points at the .NET question service (`src/server-dotnet`);
`control_plane.url` points at another dotbot dashboard acting as fleet hub. `sync_tasks` /
`sync_questions` belong to the former, the fleet registry to the latter. Neither has a
`sync_decisions` key.

### DeliveryOrchestrator

`src/server-dotnet/src/Dotbot.Server/Services/Delivery/DeliveryOrchestrator.cs` (428 lines) is real
and does route to Teams/Email/Jira/Slack via `IQuestionDeliveryProvider`. But it is bound to the
question domain, not a general notifier:

```csharp
public async Task<List<InstanceRecipient>> DeliverToAllAsync(
    QuestionInstance instance, QuestionTemplate template,
    CreateInstanceRequest request, CancellationToken ct)      // DeliveryOrchestrator.cs:48-52
```

`DeliverReminderAsync` (`:272`) and `DeliverScheduledAsync` (`:350`) take the same instance/template
pair. Delivering a decision through it means either projecting the decision onto a `QuestionInstance`
or adding a non-question entry point.

## Already Built

- **The record fields the auto-sync trigger reads.** `impact` and `stakeholders` are on every
  decision, validated and persisted — `DecisionAPI.psm1:128`, `:145`, `:172`, `:177`.
- **Local decision CRUD and its HTTP surface** — `DecisionAPI.psm1:56-292`, routed at
  `src/ui/server.ps1:2695-2775`. Nothing new is needed to read or edit a decision locally.
- **Outpost registration and heartbeat (dependency #544)** — `FleetAPI.psm1:88-143` on the server,
  `ControlPlaneClient.psm1:161-230` on the outpost. An outpost is identified, authenticated and
  reachable before any decision could be sent.
- **The identifier the endpoint is keyed on** — `runtime_id` *is* the workspace `instance_id`
  (`ControlPlaneClient.psm1:77-78`, `Dotbot.Core.psm1:210-254`).
- **An authenticated outpost→Mothership HTTP client** — `Invoke-ControlPlaneRequest`
  (`ControlPlaneClient.psm1:94-120`), already POSTing JSON with the mothership key header.
- **A shared-secret guard for fleet routes** — `Test-FleetControlPlaneAuth` (`FleetAPI.psm1:44-56`),
  applied at `src/ui/server.ps1:864-868`, `:885-889`, `:907-911`, `:924-928`, CSRF-exempted at `:808`.
- **A Decisions tab in the dashboard** — `src/ui/static/index.html:72` (tab button), `:322-355`
  (context panel with per-status counts), `:603-610` (list pane), driven by
  `src/ui/static/modules/decisions.js` (408 lines: list, expand, accept, deprecate, edit, create).
  This is a *local* decisions view.
- **Multi-channel delivery** — `DeliveryOrchestrator.cs` plus the Teams/Email/Jira/Slack providers in
  `src/server-dotnet/src/Dotbot.Server/Services/Delivery/`.
- **An outpost→Mothership push precedent** — `Send-LocalApprovalResponse`
  (`src/runtime/Modules/Dotbot.Notification/Dotbot.Notification.psm1:1025-1075`+) pushes a locally
  submitted *approval* decision to the .NET server via `POST /api/responses` using a deterministic,
  retry-idempotent response ID. That is a question response, not a decision record — but it is the
  closest existing shape for an idempotent push.

## Genuinely Absent

- **`POST /api/fleet/{instance_id}/decisions`** — no such route. The `/api/fleet/` routes end at
  `src/ui/server.ps1:959` and all five are `runtimes`-scoped.
- **`GET /api/fleet/decisions`** — no aggregation endpoint, and no filter-by-impact/status/outpost/
  stakeholder anywhere. `Get-DecisionList` (`DecisionAPI.psm1:56-92`) filters by status only, over the
  local workspace.
- **A Mothership decision store.** The issue asks for SQLite. There is **no SQLite anywhere in
  dotbot's own code** — the only hits are a .NET project *template* under `content/stacks/dotnet/`
  and a question option label in `src/server-dotnet/Send-DotbotQuestion.ps1:69`. The fleet registry is
  JSON-file-per-runtime (`FleetAPI.psm1:76-86`, `:88-118`). SQLite would be a new storage technology
  for this repo.
- **`FleetController` and `DecisionRoutingController.cs`.** There are **no MVC controllers at all** in
  `src/server-dotnet` — the server is 19 minimal-API endpoints in `Program.cs` (`:222`–`:866`; the
  file is 983 lines), none of them `/api/fleet/*`. And the fleet layer is not in the .NET server at
  all: it is the PowerShell `FleetAPI.psm1`. The issue's `.cs` filenames presume a C# fleet service
  that does not exist.
- **Stakeholder→channel routing.** Nothing maps a decision stakeholder to a delivery channel;
  `DeliveryOrchestrator.DeliverToAllAsync` (`:48-52`) takes a `QuestionInstance`, not a decision.
- **`Sync-Decisions`, and `MothershipClient.psm1` itself.** Neither the function nor a file by that
  name exists; the outpost client is `ControlPlaneClient.psm1`. `git log -S"MothershipClient"` and
  `git log -S"Sync-Decisions"` return only prior *proposal documents* from earlier runs of this
  workflow — no implementation commit.
- **An auto-sync trigger.** `New-Decision` (`DecisionAPI.psm1:184-186`) and MCP `decision_create`
  (`script.ps1:73-81`) write the file and return; there is no post-create hook of any kind.
- **`dotbot decision sync --id <id>`, and `dotbot decision` at all.** The CLI dispatch table
  (`bin/dotbot.ps1:765-855`) has `init, workflow, registry, install, run, tasks, resume, list,
  profiles, status, go, studio, doctor, serve, runtime, runtime-status, logs, prune-branches, update,
  help` — no `decision` command, and `src/cli/` has no `decision-*.ps1`.
- **The `version` field and everything built on it.** No decision record carries `version`
  (`DecisionAPI.psm1:161-179`); no writer increments one; grepping `version` across
  `DecisionAPI.psm1` and all seven `src/mcp/tools/decision-*/script.ps1` returns nothing. So: no
  `409`, no server-record-in-409-body, no `force: true`, no conflict diff UI, no audit log of
  superseded versions. All five acceptance criteria in the conflict-resolution section are unbuilt.
- **A cross-outpost decisions view.** `src/ui/static/modules/decisions.js` has no sync, conflict,
  version, fleet or outpost concept (the only `sync`-family matches in the file are the `async`
  keyword). The Decisions tab reads `/api/decisions` — this outpost only. Note also that the issue's
  "Studio UI" is a separate app (`src/studio-ui/`, a React workflow editor: `App.tsx`, `Canvas.tsx`,
  `WorkflowPicker.tsx`, …) with no decisions surface at all — the conflict UI belongs in the
  dashboard, not there.
- **A `sync_decisions` setting.** Absent from both `mothership` (`settings.default.json:84-95`) and
  `control_plane` (`:96-101`).
- **`/api/decisions` proxy passthrough** — not in `Convert-FleetApiPathToRuntimePath`'s whitelist
  (`FleetAPI.psm1:195-213`), so even read-through is blocked today.

## Dependency Reality

**#544 — "Fleet server: MothershipClient rename, registration & heartbeat" — CLOSED as COMPLETED
2026-08-20. Substantively done; the rename was not.**
Registration, heartbeat, deregistration, the command queue and the proxy all exist and are wired end
to end: `FleetAPI.psm1:88-154` plus `src/ui/server.ps1:851-959` on the server,
`ControlPlaneClient.psm1:161-246` on the outpost. An outpost is registered and identified by its
`instance_id` before it could sync anything, so #596's precondition genuinely holds. But the file is
still `ControlPlaneClient.psm1` — `MothershipClient.psm1` does not exist, and
`git log -S"MothershipClient"` finds no implementation commit. #596 names `MothershipClient.psm1` as
the file to extend; that name is inherited from #544's unfulfilled rename, not from the tree.

**#547 — "Fleet dashboard: UI scaffolding with mock data" — CLOSED as COMPLETED 2026-08-20. Only
partly evidenced in the tree, and there is no Decisions tab on it.**
What exists is `src/ui/static/modules/fleet.js` (89 lines) — a runtime *picker*: a dropdown fed by
`GET /api/fleet/runtimes` (`fleet.js:36`) that stores a selection in localStorage and reloads the
page (`:74-87`). There is no fleet dashboard page and no tabbed fleet view. The Decisions tab that
does exist (`index.html:72`, `:603-610`) belongs to the *project* dashboard and reads the local
`/api/decisions`. So #596's assumption that "decision appears in Mothership Decisions tab (#547)" has
no surface to land on — that view has to be built, or the existing local one extended.

**#98 — "Project team and roles (v4 phase 14)" — OPEN. Not built.**
`grep -rln "people"` over `src/` and `content/settings` returns nothing; there is no People registry
and no stakeholder resolution anywhere. The issue marks this optional with an email-list fallback,
and that fallback is what will have to be used — `stakeholders` is already a plain string array on
the record (`DecisionAPI.psm1:145`, `:172`).

**#95 — "Mothership AlertService — fleet health stale detection and alert delivery" — OPEN.**
Cited as a reference rather than a dependency. Not built; no AlertService in the tree.

**Prior art on this issue.** `git log -S` surfaces two earlier runs of this same `propose-from-issue`
workflow against #596, on unmerged branches — `b4e7389` / `36fc558`
(`origin/workflow/propose-from-issue-rHKp`) and `faa262f` / `e627990`. They produced
`issue-context.md`, `issue-options.md` and `issue-proposal.md` under
`.bot/workspace/product/briefing/` plus a decision record; none touched a source file, and none is an
ancestor of HEAD. No implementation of #596 has ever landed.

## Affected Files

| Path | Role |
|---|---|
| `src/ui/modules/DecisionAPI.psm1` | Decision CRUD and the record shape; where `version` and any post-write sync hook must land (`:161-179`, `:184`, `:226`, `:288`). |
| `src/ui/modules/FleetAPI.psm1` | Fleet registry, auth, proxy whitelist, command queue; host for the Mothership-side decision store and the `/api/fleet/**/decisions` handlers (`:44-56`, `:76-118`, `:195-213`). |
| `src/ui/server.ps1` | HTTP route table — fleet routes `:851-959`, decision routes `:2695-2775`, CSRF exemption `:808`. New routes go here. |
| `src/runtime/Modules/Dotbot.Runtime/Private/ControlPlaneClient.psm1` | Outpost→Mothership client and heartbeat loop; the real home of `Sync-Decisions` (`:94-120`, `:161-230`). |
| `src/runtime/Modules/Dotbot.Core/Dotbot.Core.psm1` | `Get-OrCreateWorkspaceInstanceId` (`:210-254`) — the `{instance_id}` the endpoint is keyed on. |
| `src/mcp/tools/decision-create/script.ps1` | Second, independent decision writer (`:41-73`); auto-sync and `version` must cover it too. |
| `src/mcp/tools/decision-update/script.ps1` | Third writer — the edit path a `version` increment must hook. |
| `src/mcp/tools/decision-mark-{accepted,deprecated,superseded}/script.ps1` | Status-transition writers; the "status from higher version wins" rule touches these. |
| `content/settings/settings.default.json` | `instance_id` (`:2`), `mothership` (`:84-95`), `control_plane` (`:96-101`) — where a `sync_decisions` key would be declared. |
| `src/ui/static/modules/decisions.js` | Decisions tab behaviour (408 lines); conflict diff and keep-local / keep-server UI land here. |
| `src/ui/static/index.html` | Decisions tab markup (`:72`, `:322-355`, `:603-610`). |
| `src/ui/static/modules/fleet.js` | Existing fleet runtime picker (89 lines) — the only fleet UI that exists. |
| `src/server-dotnet/src/Dotbot.Server/Services/Delivery/DeliveryOrchestrator.cs` | Multi-channel delivery, currently question-bound (`:48-52`); routing a decision needs a non-question entry point. |
| `src/server-dotnet/src/Dotbot.Server/Program.cs` | The .NET server's complete endpoint set (`:222-866`) — evidence there is no fleet layer or controller there. |
| `bin/dotbot.ps1` | CLI dispatch (`:765-855`) — where a `decision` command would be registered. |
