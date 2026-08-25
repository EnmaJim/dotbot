# Approach Options: Issue #596

## What Needs Building

Nothing about pushing a decision out of an outpost exists today. Absent are: the two routes
(`POST /api/fleet/{instance_id}/decisions`, `GET /api/fleet/decisions` with impact/status/outpost/
stakeholder filters), a Mothership-side decision store, an auto-sync trigger on the write paths, a
`dotbot decision sync --id` CLI verb (there is no `decision` command at all), stakeholder-to-channel
routing for a decision (`DeliveryOrchestrator` is bound to `QuestionInstance`), a cross-outpost
decisions view, a `sync_decisions` setting, and the entire optimistic-concurrency half — no record
carries a `version` field, so `409 Conflict`, the server-record-in-body, `force: true`, the diff UI
and the conflict audit log are all unbuilt. Two facts shape the cost: the fleet layer is PowerShell
(`src/ui/modules/FleetAPI.psm1`), not the C# `FleetController` / `DecisionRoutingController.cs` the
issue names, and there is no SQLite anywhere in dotbot's own code. Also, decisions have two
independent writer families — `DecisionAPI.psm1:111-292` and five `src/mcp/tools/decision-*/script.ps1`
that write the file themselves — so any `version` increment or sync hook must reach both.

## Option A - Outbox on the heartbeat

**Builds:**
- `version` (int, from 1) and `updated_at` on the record, stamped by one new shared module
  `src/runtime/Modules/Dotbot.Decisions/` exposing `Set-DecisionVersionStamp` and
  `Add-DecisionSyncOutboxEntry`. Both writer families already have a loading path for runtime modules
  (`src/mcp/dotbot-mcp.ps1:78-85`; `src/ui/server.ps1` imports its modules the same way), so the
  eight write sites — `DecisionAPI.psm1:184`, `:226`, `:288`, plus the five MCP writers — each gain a
  one-line call rather than a rewrite.
- An outbox: on write, when `impact -eq 'high'` or `stakeholders` is non-empty (or on manual sync),
  drop `<BotRoot>/.control/fleet/decision-outbox/<dec-id>.json`.
- Drain on the channel that already runs: the heartbeat runspace
  (`ControlPlaneClient.psm1:181-230`) gains one step per tick that POSTs each outbox entry through
  `Invoke-ControlPlaneRequest` (`:94-120`, already stamping `X-Dotbot-Mothership-Key`), deleting the
  entry on 2xx and retaining it with the server record on 409. Retry is free — the next tick.
- Mothership store: `Add-FleetDecision` / `Get-FleetDecisions` in `FleetAPI.psm1`, one JSON file per
  record under `<ControlDir>/fleet/decisions/<instance_id>/<dec-id>.json` via the existing atomic
  `Write-FleetJson` (`:76-86`), with conflicts appended to `fleet/decisions/_audit/<dec-id>.jsonl`.
- Two routes inserted into the fleet block at `src/ui/server.ps1:851-959`, guarded by
  `Test-FleetControlPlaneAuth` exactly as its five neighbours are. The version compare lives in
  `Add-FleetDecision`: a lower incoming version returns `409` carrying `server_record`; `force: true`
  overwrites and writes both sides to the audit log.
- Delivery with no C# change: `Send-DecisionNotification` in `Dotbot.Notification.psm1` calling the
  existing `Send-ServerNotification` (`:105-175`) with `recipients` taken from `stakeholders`. That
  reaches `DeliveryOrchestrator` and the Teams/Email/Jira/Slack providers unmodified.
- A `decision` verb in `bin/dotbot.ps1:765-855` dispatching to `src/cli/decision.ps1`
  (`sync --id`, `--force`).
- UI: an "All outposts" scope on the existing Decisions tab fed by `GET /api/fleet/decisions`, plus a
  conflict badge and a keep-local / keep-server diff in `src/ui/static/modules/decisions.js`.

**Reuses:** the heartbeat loop as transport; `Invoke-ControlPlaneRequest`; `Write-FleetJson`;
`Test-FleetControlPlaneAuth` and its CSRF exemption (`server.ps1:808`); the whole existing
question-card delivery chain; the existing Decisions tab.

**Cost:** Medium, single-language. One small module, two `FleetAPI` functions, two routes, one CLI
file, one notification function, roughly eight one-line edits at the write sites, and the
`decisions.js` work. No new storage technology, no new process, no .NET change.

**Risk:** The version stamp is added at eight call sites — miss one and that writer omits or resets
`version`, which is precisely where the 409 logic goes wrong, and the failure is silent. The drain
runs only while a runtime with `control_plane.enabled` is up, so a decision made with the runtime
down syncs late rather than never. Stakeholders receive a question-shaped card, which reads oddly for
an informational decision.

**Leaves open:** No SQLite — the aggregated read is a directory scan, adequate at a fleet scale of
tens to hundreds of records but not a query engine. No per-stakeholder channel routing: every
stakeholder gets the configured channel until #98 lands a people registry. No dedicated fleet
dashboard page — the cross-outpost view is a scope filter on the project dashboard's tab, because
#547's fleet view does not actually exist in the tree.

## Option B - Shared decision store and a fleet decision service

**Builds:**
- `src/runtime/Modules/Dotbot.Decisions/` as the single owner of the record: mint, read, update,
  status transition, `version`/`updated_at`, and a post-write hook list. `DecisionAPI.psm1:56-292`
  becomes a thin HTTP shim over it and all seven `src/mcp/tools/decision-*/script.ps1` collapse to
  argument marshalling. This removes the duplicate-writer problem instead of tolerating it.
- Sync as a registered post-write hook, dispatched inline with a bounded timeout and falling back to
  a queue file. A decision therefore syncs at the moment it is made, from whichever process made it,
  with no runtime required.
- `src/ui/modules/FleetDecisionAPI.psm1` on the Mothership: a per-record store plus a maintained
  `fleet/decisions/index.json`, so `GET /api/fleet/decisions` filters an index rather than scanning;
  an append-only conflict audit; and `/api/decisions` added to `Convert-FleetApiPathToRuntimePath`
  (`FleetAPI.psm1:195-213`) so the Mothership can also read a live outpost through the proxy.
- A non-question delivery seam: `DeliverDecisionAsync` alongside `DeliverToAllAsync`
  (`DeliveryOrchestrator.cs:48-52`) plus a `POST /api/decisions/deliver` minimal-API endpoint in
  `Program.cs`. Decisions get first-class cards, and stakeholder-to-channel mapping lands here with
  an email-list fallback for the unbuilt #98.
- A full `dotbot decision` group (`list`, `show`, `sync`, `resolve`) and a new Fleet - Decisions pane
  in the dashboard carrying the diff and resolution UI.

**Reuses:** fleet auth, `Write-FleetJson`, the control-plane HTTP client, and the existing delivery
providers behind the new entry point.

**Cost:** Large, two languages. Twelve-plus files including all seven MCP scripts, two C# files, a
new PowerShell module that needs real tests of its own, and a new dashboard pane.

**Risk:** The extraction is a behaviour-preserving refactor over the only durable record of project
decisions; a regression malforms or loses decision files, and existing records in both stores need a
`version` backfill migration. Extending `DeliveryOrchestrator` to a second entity pulls the template
and response-settings shapes into a use they were not designed for. Most of the cost is paid before
any acceptance criterion in the issue is demonstrable.

**Leaves open:** Still no SQLite. #98 stakeholder identity is still unresolved behind an email
fallback. The Studio UI stays untouched — correctly, since the conflict UI belongs to the dashboard.

## Recommendation

**Option A.** The issue's framing — `MothershipClient.psm1`, `FleetController`,
`DecisionRoutingController.cs`, SQLite — describes a system that does not exist here, and Option B
spends most of its budget constructing that framing rather than the behaviour asked for. Option A
lands the complete contract (push, `version`/409/`force`, conflict audit, filtered aggregate read,
stakeholder delivery, CLI, conflict UI) on channels that already run in production: the heartbeat
loop and the question-card delivery path. Its honest weakness is the duplicated version stamp across
eight writers, and that is contained by putting the stamp in the one shared module both families can
already load; if that duplication turns out to be where the 409 bugs come from, B's extraction
remains available as a follow-up and A does not make it harder.

## Decision

**Selected: Option A - Outbox on the heartbeat.**

Operator's answer, verbatim:

> A: Outbox on the heartbeat

The proposal must therefore specify, for Option A only:

- **Shared stamping module.** `src/runtime/Modules/Dotbot.Decisions/` exposing
  `Set-DecisionVersionStamp` and `Add-DecisionSyncOutboxEntry`, loadable by both writer families via
  the paths they already use (`src/mcp/dotbot-mcp.ps1:78-85`, `src/ui/server.ps1`). The record gains
  `version` (int, from 1) and `updated_at`.
- **All eight write sites enumerated explicitly** — `DecisionAPI.psm1:184`, `:226`, `:288` and the
  five `src/mcp/tools/decision-*/script.ps1` writers — each with the one-line call it receives. This
  is the identified silent-failure risk, so the proposal must name every site and state how a missed
  one is detected (a version-presence assertion in the sync path or a test that walks the writers)
  rather than leaving it to review.
- **Outbox and drain.** Enqueue to `<BotRoot>/.control/fleet/decision-outbox/<dec-id>.json` when
  `impact -eq 'high'`, when `stakeholders` is non-empty, or on manual sync. Drain one step per
  heartbeat tick in `ControlPlaneClient.psm1:181-230` through `Invoke-ControlPlaneRequest` (`:94-120`):
  delete on 2xx, retain plus stash the server record on 409, retry on the next tick. State the
  accepted consequence that a decision made with the runtime down syncs late, not never.
- **Mothership store and routes.** `Add-FleetDecision` / `Get-FleetDecisions` in
  `src/ui/modules/FleetAPI.psm1`, one JSON file per record under
  `<ControlDir>/fleet/decisions/<instance_id>/<dec-id>.json` written with the existing atomic
  `Write-FleetJson` (`:76-86`); conflicts appended to `fleet/decisions/_audit/<dec-id>.jsonl`.
  `POST /api/fleet/{instance_id}/decisions` and `GET /api/fleet/decisions` (impact/status/outpost/
  stakeholder filters) inserted into the fleet block at `src/ui/server.ps1:851-959` behind
  `Test-FleetControlPlaneAuth`, matching its five neighbours and the CSRF exemption at `:808`.
- **Optimistic concurrency.** Version compare inside `Add-FleetDecision`: lower incoming version
  returns `409` carrying `server_record`; `force: true` overwrites and writes both sides to the audit
  log.
- **Delivery with no .NET change.** `Send-DecisionNotification` in `Dotbot.Notification.psm1` over
  the existing `Send-ServerNotification` (`:105-175`), `recipients` from `stakeholders`, reaching
  `DeliveryOrchestrator` and the Teams/Email/Jira/Slack providers unmodified. The proposal should
  acknowledge the question-shaped card as a known cosmetic compromise.
- **CLI.** A `decision` verb in `bin/dotbot.ps1:765-855` dispatching to `src/cli/decision.ps1` with
  `sync --id` and `--force`.
- **UI.** An "All outposts" scope on the existing Decisions tab fed by `GET /api/fleet/decisions`,
  plus the conflict badge and keep-local / keep-server diff in `src/ui/static/modules/decisions.js`.
- **The `sync_decisions` setting** and where it is read.

Out of scope, and to be stated as such rather than silently dropped: extracting the writers into a
single owning module, any change to `DeliveryOrchestrator.cs` or `Program.cs`, a dedicated Fleet -
Decisions dashboard pane, SQLite or any query engine (the aggregate read is a directory scan), and
per-stakeholder channel routing (blocked on the people registry in #98). Option B is not to be
revisited; it stays available as a later follow-up and Option A does not foreclose it.
