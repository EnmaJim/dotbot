# Issue #596: Decision sync — push outpost decisions to Mothership for cross-project visibility

| Field | Value |
|---|---|
| Repository | andresharpe/dotbot |
| State | OPEN |
| Labels | enhancement, NOW, GROW |
| Opened | 2026-07-06 |
| Comments | 0 |
| Declared dependencies | #544 (closed), #547 (closed), #98 (open, optional) |

## What Is Asked

Decision records created locally on an outpost should be pushed up to the Mothership so that high-impact or stakeholder-bearing decisions are visible across projects, not siloed in one outpost's `.bot/workspace/decisions` tree. The ask is a `POST /api/fleet/{instance_id}/decisions` ingest endpoint plus an aggregated `GET /api/fleet/decisions` read endpoint, an outpost-side `Sync-Decisions` client function with auto-sync on `impact: high` or a non-empty `stakeholders` array, a `dotbot decision sync --id <id>` manual command, and stakeholder-to-channel routing through the existing `DeliveryOrchestrator`.

A second block, appended to the body after the original report, adds optimistic-concurrency conflict resolution: a `version` integer on every decision record, `409 Conflict` when an incoming version is lower than the stored one, the server record returned in the 409 body, a Studio UI diff/resolution surface, a `force: true` re-sync flag, and an audit log that retains both conflicting versions.

## Current Surface

### Decision records — local only, JSON files on disk, no version field

`src/mcp/tools/decision-create/script.ps1:51-73` writes the canonical record shape. The full field set is:

```
id, title, type, status, date, context, decision, consequences,
alternatives_considered, stakeholders, related_task_ids,
related_decision_ids, supersedes, superseded_by, tags, impact,
deprecation_reason
```

The file lands at `.bot/workspace/decisions/<status>/<id>-<slug>.json` (`script.ps1:47-49,71-73`). `impact` is validated against `high|medium|low` at `script.ps1:27-28`, and `stakeholders` is already carried as a free-form array (`script.ps1:10,61`) — both discriminators the issue's auto-sync trigger needs are therefore already on the record.

`src/ui/modules/DecisionAPI.psm1` is the same model behind the dashboard: `New-Decision` (`:111-187`) emits the identical 17-field `[ordered]` hashtable, `Update-Decision` (`:191-229`) rewrites the file in place, and `Set-DecisionStatus` (`:233-292`) moves the file between status directories, deleting the old path with `Remove-Item` at `:289`. There is **no `version` field in either writer**, and no history is kept — `Update-Decision` overwrites at `:226`, and `Set-DecisionStatus` destroys the prior file.

HTTP routes for decisions live in the PowerShell UI server, `src/ui/server.ps1:2693-2775`: `GET`/`POST /api/decisions` (`:2695`), `GET`/`PUT /api/decisions/{id}` (`:2721`), `POST /api/decisions/{id}/status` (`:2747`). The browser client is `src/ui/static/modules/decisions.js` (408 lines; fetches at `:54, :213, :254, :306, :369, :375`).

### The fleet control plane — exists, and is PowerShell, not C#

`src/ui/modules/FleetAPI.psm1` is the Mothership-side fleet registry. Its own header states the model: *"Runtimes register themselves with this UI server… If the registered URL is not reachable from the mothership, proxy requests fall back to an outbound command queue picked up by the runtime heartbeat loop"* (`:5-9`). Storage is one JSON file per runtime under `<ControlDir>/fleet/runtimes/` (`Get-FleetRuntimeDir`, `:36-38`; `Write-FleetJson`, `:76-86`) — atomic temp-file-plus-move, no database.

Routes are wired in `src/ui/server.ps1:851-959`:

| Route | Line |
|---|---|
| `GET /api/fleet/runtimes` | 851 |
| `POST /api/fleet/runtimes/register` | 857 |
| `POST /api/fleet/runtimes/{id}/heartbeat` | 878 |
| `POST /api/fleet/runtimes/{id}/deregister` | 900 |
| `POST /api/fleet/runtimes/{id}/commands/{cmd}/result` | 917 |
| `* /api/fleet/runtimes/{id}/proxy/api/...` | 940 |

Auth is a shared secret compared against `settings.control_plane.api_key`, sent as the `X-Dotbot-Mothership-Key` header (`FleetAPI.psm1:44-56`). `src/ui/server.ps1:806-814` exempts `/api/fleet/runtimes/*` calls carrying a valid key from the CSRF header requirement — a new machine-to-machine fleet route must be added to that exemption or POSTs to it will be rejected with 403.

### Outpost-side client — exists, named `ControlPlaneClient.psm1`

`src/runtime/Modules/Dotbot.Runtime/Private/ControlPlaneClient.psm1` is the outpost half. `Invoke-ControlPlaneRequest` (`:94-120`) is the generic signed POST/GET helper and sets the `X-Dotbot-Mothership-Key` header (`:105-107`). `Start-ControlPlaneRegistration` (`:161-229`) registers at `:174`, then runs a heartbeat loop in a background runspace (`:181-218`) that also drains queued commands (`:190-195`). `Get-RuntimeRegistrationPayload:60-78` derives `runtime_id` from `.bot/.control/settings.json` → `instance_id`, so the issue's `{instance_id}` path segment and the existing `runtime_id` are the same identifier.

### Delivery — exists, but is question-shaped

`src/server-dotnet/src/Dotbot.Server/Services/Delivery/DeliveryOrchestrator.cs` (428 lines) exposes `DeliverToAllAsync` (`:48`), `DeliverReminderAsync` (`:272`) and `DeliverScheduledAsync` (`:350`) over Teams/Email/Jira/Slack providers. Its input contract is not generic: `DeliveryContext` in `IQuestionDeliveryProvider.cs:11-23` declares `public required QuestionInstance Instance` and `public required QuestionTemplate Template`. A decision cannot be handed to this orchestrator without either projecting it into a `QuestionInstance`/`QuestionTemplate` pair or widening the contract.

### Settings — the sibling keys the issue proposes already exist

`content/settings/settings.default.json:84-101` holds two separate sections:

```json
"mothership": {
  "enabled": false, "server_url": "", "api_key": "", "channel": "teams",
  "recipients": [], "project_name": "", "project_description": "",
  "poll_interval_seconds": 30, "sync_tasks": true, "sync_questions": true
},
"control_plane": { "enabled": false, "url": "", "api_key": "", "heartbeat_seconds": 5 }
```

`sync_tasks` and `sync_questions` are the direct neighbours of the missing `sync_decisions`. They are plumbed at `src/runtime/Modules/Dotbot.Notification/Dotbot.Notification.psm1:49-50`, defaulted and merged at `src/ui/modules/SettingsAPI.psm1:1049-1050,1101-1102`, accepted on write at `SettingsAPI.psm1:1165-1166`, and bound to checkboxes at `src/ui/static/modules/controls.js:1541,1544`. Adding `sync_decisions` means touching those five sites.

Note that the two sections address **two different servers**: `mothership.server_url` points at the .NET `Dotbot.Server` (question and notification delivery), while `control_plane.url` points at the PowerShell UI server acting as fleet control plane. `Get-NotificationSettings` (`Dotbot.Notification.psm1:20-74`) reads the former, with a legacy `notifications` fallback at `:61-63`.

## Already Built

- **Outpost registration and heartbeat** — `ControlPlaneClient.psm1:161-229` plus `FleetAPI.psm1:88-141`. This is the `#544` prerequisite and it works.
- **A signed, authenticated outpost→Mothership request channel** — `Invoke-ControlPlaneRequest` (`ControlPlaneClient.psm1:94-120`) against `Test-FleetControlPlaneAuth` (`FleetAPI.psm1:44-56`). A `Sync-Decisions` function needs no new transport and no new auth scheme; it needs one more `-Path`.
- **A store-and-forward fallback for unreachable outposts** — `New-FleetRuntimeCommand` / `Get-PendingFleetCommands` / `Set-FleetCommandResult` (`FleetAPI.psm1:247-306`), with `Invoke-FleetRuntimeProxy` (`:327-358`) choosing direct-then-queue.
- **`stakeholders` and `impact` on the decision record** — `decision-create/script.ps1:10,14,61,67`. The auto-sync trigger predicate can be evaluated against the existing record with no schema change.
- **A JSON-file fleet store with atomic writes** — `Write-FleetJson` (`FleetAPI.psm1:76-86`). This is the established persistence idiom on the Mothership fleet side.
- **A multi-channel delivery orchestrator** — `DeliveryOrchestrator.cs:48-427`, wired to Teams, Email, Jira and Slack providers.
- **A per-project Decisions tab in the outpost dashboard** — `src/ui/static/index.html:72` (tab button), `:602-610` (pane), driven by `src/ui/static/modules/decisions.js`. This is local-project only; it is not the cross-outpost view the issue describes.
- **Decision MCP tools** — seven tools under `src/mcp/tools/decision-*` (create, get, list, update, mark-accepted, mark-deprecated, mark-superseded).

## Genuinely Absent

- **`POST /api/fleet/{instance_id}/decisions`** — no such route. `grep -rn "api/fleet"` across the repository returns only the six `runtimes` routes listed above; nothing under `/api/fleet/decisions` exists in any file.
- **`GET /api/fleet/decisions`** — absent, along with any cross-outpost aggregation or filtering by impact, status, outpost or stakeholder.
- **Any Mothership-side decision store** — nothing accumulates decisions from more than one outpost. `<ControlDir>/fleet/` holds `runtimes/` and `commands/` only (`FleetAPI.psm1:36-42`).
- **`Sync-Decisions`** — no such function in any module. `grep -rni "sync-decisions|sync_decisions"` over `src content bin docs tests` returns nothing.
- **The `sync_decisions` setting** — absent from `settings.default.json`, from `Dotbot.Notification.psm1` and from `SettingsAPI.psm1`.
- **`dotbot decision sync`** — there is no `decision` command at all. The top-level dispatch in `bin/dotbot.ps1:764-856` covers `init, workflow, registry, install, run, tasks, resume, list, profiles, status, go, studio, doctor, serve, runtime, runtime-status, logs, prune-branches, update, help`. A new command means a `switch` arm plus a new script in `src/cli/`.
- **`DecisionRoutingController.cs`** — absent, as is any stakeholder-to-channel resolver.
- **The `version` field, and therefore all five conflict-resolution acceptance criteria** — no `version` on the record in either writer (`decision-create/script.ps1:51-69`, `DecisionAPI.psm1:161-179`), no increment on edit (`Update-Decision:191-229` bumps only `date`, at `:198`), no 409 path, no `force` flag.
- **A decision audit log** — nothing. `Update-Decision:226` overwrites the file and `Set-DecisionStatus:289` deletes the prior path, so pre-edit content is unrecoverable. Preserving both sides of a conflict requires a new store, not a change to an existing one.
- **A Studio UI decision surface of any kind** — `grep -rln "decision" src/studio-ui -i` returns nothing. `src/studio-ui` (React/Vite, `src/client/{components,hooks,model,services,styles}`) has no decision components, and `StudioAPI.psm1` (622 lines) exposes no decision endpoints. The acceptance criterion "Studio UI surfaces conflict with diff and resolution options" has no host surface — decisions are rendered only by the older `src/ui` dashboard.
- **Fleet proxy reachability for decisions** — `Convert-FleetApiPathToRuntimePath` (`FleetAPI.psm1:195-213`) is an explicit allow-list of 13 path patterns and contains no `/api/decisions` mapping, so it returns `$null` and the proxy 404s at `:337-339`. Separately, the runtime HTTP API (`src/runtime/Modules/Dotbot.Runtime/Private/HttpServer.psm1`) exposes no decision endpoints at all — the only decision routes in the codebase are on the UI server, reading the local disk tree. The Mothership therefore cannot pull a decision from an outpost even through the existing proxy.

## Dependency Reality

### #544 — "Fleet server: MothershipClient rename, registration & heartbeat" — CLOSED 2026-08-20. Partially real.

Registration and heartbeat are genuinely built, and those are the parts #596 actually depends on: `ControlPlaneClient.psm1:161-229` (client) and `FleetAPI.psm1:88-141` with `src/ui/server.ps1:857-898` (server). The dependency is satisfied for #596's purposes.

Two of #544's own checkboxes were not delivered, and #596 quotes both as if they were:

- The `NotificationClient.psm1` → `MothershipClient.psm1` rename did not happen. `src/mcp/modules/NotificationClient.psm1` still exists and is now a 14-line compatibility shim forwarding to `Dotbot.Notification` (`:11-14`). There is no file named `MothershipClient.psm1` anywhere in the repository. **The `Sync-Decisions` function that #596 asks to "add to `MothershipClient.psm1`" has no such host file.** The real candidates are `ControlPlaneClient.psm1` (fleet transport, already carries the correct auth header) or `Dotbot.Notification.psm1` (the `mothership.server_url` transport).
- `FleetController` was never implemented as a controller. There are **no `*Controller*.cs` files in the repository at all**; the .NET server uses minimal APIs registered in `Program.cs` (`MapPost`/`MapGet` at `:222-866`), and the fleet endpoints live in PowerShell at `src/ui/server.ps1:851-959`. Both `FleetController` and `DecisionRoutingController.cs` as named in #596 describe an architecture this codebase does not have.

### #547 — "Fleet dashboard: UI scaffolding with mock data" — CLOSED 2026-08-20. Not real for the part #596 relies on.

#596 cites #547 as the surface where "Decision appears in Mothership Decisions tab". #547's body asks to "Restructure Mothership tabs: Fleet · Decisions · People · Settings" and to "Implement Fleet home screen as the Mothership landing page". The Mothership dashboard today is `src/server-dotnet/src/Dotbot.Server/Pages/Index.cshtml:31-39`, and its three tabs are **Overview, By Person, By Project** — no Fleet tab, no Decisions tab, no People tab. The only fleet UI anywhere is `src/ui/static/modules/fleet.js`, 89 lines, a runtime *picker* dropdown (`refreshFleetRuntimes:30-72`, `initializeFleetPicker:74-87`) bound to `src/ui/static/index.html:35-37` — not a fleet home screen. **There is no Mothership Decisions tab for a synced decision to appear in.** This is a prerequisite #596 assumes and cannot rely on.

### #98 — "Project team and roles (v4 phase 14)" — OPEN. Absent, as the issue anticipated.

No people registry exists: no `people`-named module, service or settings section anywhere in `src`. #596 marks this optional with an email-list fallback, which is the correct reading — stakeholder resolution must use the raw `stakeholders` string array on the decision record (`decision-create/script.ps1:61`) or `mothership.recipients` (`settings.default.json:89`).

### #95 — "Mothership AlertService — fleet health stale detection and alert delivery" — OPEN.

Referenced by #596 as context, not as a dependency. Partial staleness logic does already exist: `Get-FleetRuntimePublicRecord` (`FleetAPI.psm1:155-184`) reports a runtime as `stale` when its last heartbeat is more than 30 seconds old (`:164`).

### Storage-technology mismatch

#596 specifies a "Mothership decision store (SQLite)". There is no SQLite anywhere in the repository — the only occurrence of the string is a sample answer option in `src/server-dotnet/Send-DotbotQuestion.ps1:69`. The .NET server persists JSON to Azure Blob Storage (`src/server-dotnet/src/Dotbot.Server/Services/InstanceAndResponseStorage.cs`, `InstanceStorageService:44-96`, `BlobContainerClient` at `:46,57`), and the fleet control plane persists JSON files to disk (`FleetAPI.psm1:76-86`). Adopting SQLite would introduce a third persistence technology; both incumbent idioms are available instead.

### A prior proposal for this issue already exists, unmerged

Branch `origin/workflow/propose-from-issue-ZkEx` carries three commits from 2026-08-24 — `faa262f` (issue-context.md), `df7c81f` (issue-options.md) and `e627990` (issue-proposal.md plus an accepted decision record `dec-a47eca05-sync-outpost-decisions-to-the-mothership-by-riding-the-exist.json`). `git merge-base --is-ancestor faa262f HEAD` reports not-an-ancestor, so none of it is on `main` or on this branch. That prior output is a proposal only — no implementation came from it, and nothing in the source tree changed as a result.

## Affected Files

| Path | Role |
|---|---|
| `src/ui/modules/FleetAPI.psm1` | Mothership fleet registry and proxy; host for decision ingest/aggregate functions and their JSON store |
| `src/ui/server.ps1` | Route table — new `/api/fleet/.../decisions` arms near `:851-959`; CSRF exemption at `:806-814`; existing decision routes at `:2693-2775` |
| `src/runtime/Modules/Dotbot.Runtime/Private/ControlPlaneClient.psm1` | Outpost fleet client with the correct auth header; the real host for `Sync-Decisions` |
| `src/mcp/tools/decision-create/script.ps1` | Canonical decision writer (`:51-73`); where `version` must originate |
| `src/ui/modules/DecisionAPI.psm1` | Second decision writer (`New-Decision:111-187`, `Update-Decision:191-229`, `Set-DecisionStatus:233-292`); must increment `version` and stop discarding prior content |
| `content/settings/settings.default.json` | `mothership` (`:84-95`) and `control_plane` (`:96-101`) sections; home of `sync_decisions` |
| `src/ui/modules/SettingsAPI.psm1` | Mothership settings defaults and merge (`:1049-1050`, `:1101-1102`) and write path (`:1165-1166`) |
| `src/runtime/Modules/Dotbot.Notification/Dotbot.Notification.psm1` | Mothership settings reader (`:20-74`), with `sync_tasks`/`sync_questions` at `:49-50` |
| `src/ui/static/modules/controls.js` | Sync-toggle checkboxes (`:1541`, `:1544`) |
| `bin/dotbot.ps1` | CLI dispatch (`:764-856`); needs a `decision` arm |
| `src/cli/` | A new `decision-sync.ps1` would live here, alongside the existing 21 command scripts |
| `src/server-dotnet/src/Dotbot.Server/Services/Delivery/DeliveryOrchestrator.cs` | Multi-channel delivery (`:48-427`); reachable only if a decision can be shaped into its context type |
| `src/server-dotnet/src/Dotbot.Server/Services/Delivery/IQuestionDeliveryProvider.cs` | `DeliveryContext` requires `QuestionInstance` + `QuestionTemplate` (`:11-23`) — the constraint to design around |
| `src/ui/static/modules/decisions.js` | Local decisions UI (408 lines); no sync, version, conflict or diff affordance |
| `src/server-dotnet/src/Dotbot.Server/Pages/Index.cshtml` | Mothership dashboard tabs (`:31-39`) — Overview/By Person/By Project; no Decisions tab |
| `src/ui/static/modules/fleet.js` | Runtime picker (89 lines); the only existing fleet UI |
| `src/studio-ui/` | React studio; contains no decision surface at all, contrary to the conflict-UI acceptance criterion |
