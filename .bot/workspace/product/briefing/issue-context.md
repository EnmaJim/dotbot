# Issue #596: Decision sync — push outpost decisions to Mothership for cross-project visibility

| Field | Value |
|---|---|
| Repository | andresharpe/dotbot |
| State | OPEN |
| Labels | enhancement, NOW, GROW |
| Opened | 2026-07-06 |
| Comments | 0 |
| Declared dependencies | #544, #547, #98 (optional) |

## What Is Asked

Give decision records cross-project visibility: when an outpost creates a high-impact decision (or one with an explicit `stakeholders` list), push it to the Mothership so it is visible and actionable outside the originating project. Server side wants a `POST /api/fleet/{instance_id}/decisions` ingest endpoint, a Mothership-side decision store, an aggregated `GET /api/fleet/decisions` with filtering, and stakeholder-to-channel routing through the existing `DeliveryOrchestrator`. Outpost side wants an auto-sync trigger on creation plus a manual `dotbot decision sync --id <id>`. A later-appended section adds optimistic-concurrency conflict handling: a `version` integer on every decision, `409 Conflict` on stale sync, a diff/resolution UI, a `force: true` re-sync, and an audit log that keeps both conflicting versions.

## Current Surface

**Decision records — file-backed, per-project, no versioning.**

`src/ui/modules/DecisionAPI.psm1` is the whole decision model. Records live as one JSON file per decision under `.bot/workspace/decisions/<status>/` — the status *is* the directory:

```powershell
# src/ui/modules/DecisionAPI.psm1:21
function Get-DecisionsBaseDir {
    return (Join-Path $script:Config.BotRoot "workspace/decisions")
}
```

- `Find-DecisionFile` (L40–53) locates a record by scanning `proposed`, `accepted`, `deprecated`, `superseded`.
- `New-Decision` (L111–187) builds the canonical record shape at L161–179. Every field the issue's routing block needs is already there: `stakeholders` (L171) and `impact` (L177, validated to `high|medium|low` at L124/L130). There is **no `version` field**.
- `Update-Decision` (L191–228) rewrites the file in place. It bumps `date` (L197) and nothing else — no version increment, no prior-state capture.
- `Set-DecisionStatus` (L233–290) moves the file between status directories and deletes the source (L288). No history is retained.

The MCP tool `src/mcp/tools/decision-create/script.ps1` writes the same shape independently (record literal at L51–69, `stakeholders` L61, `impact` L67) — it does **not** call into `DecisionAPI.psm1`. Any new field or sync hook has to land in both writers.

HTTP surface is in `src/ui/server.ps1`: `/api/decisions` GET+POST (L2695–2719), `/api/decisions/{id}` GET+PUT/PATCH (L2721–2745), `/api/decisions/{id}/status` POST (L2747–2775). All project-local.

**Fleet layer — a runtime registry and proxy, not a decision store.**

`src/ui/modules/FleetAPI.psm1` (370 lines) is the Mothership side. Storage is JSON-on-disk under `.bot/.control/fleet/`:

```powershell
# src/ui/modules/FleetAPI.psm1:36-42
function Get-FleetRuntimeDir  { return Join-Path $script:Config.ControlDir (Join-Path 'fleet' 'runtimes') }
function Get-FleetCommandRoot { return Join-Path $script:Config.ControlDir (Join-Path 'fleet' 'commands') }
```

- `Register-FleetRuntime` (L88–117) — the registration record shape; `Update-FleetRuntimeHeartbeat` (L120–141); `Unregister-FleetRuntime` (L143); `Get-FleetRuntimes` (L186–193).
- `Test-FleetControlPlaneAuth` (L44–56) is the auth gate: compares header `X-Dotbot-Mothership-Key` against `settings.control_plane.api_key`, and **returns `$true` when no key is configured**.
- `Invoke-FleetRuntimeProxy` (L327–357) proxies Mothership→outpost calls, falling back to a queued-command path when the outpost URL is unreachable. Its allowlist `Convert-FleetApiPathToRuntimePath` (L195–213) maps ~14 paths; `/api/decisions*` is **not** among them.
- `Write-FleetJson` (L76–86) is the atomic write helper (temp file + `Move-Item -Force`) any new store would reuse.

Routes are dispatched from `src/ui/server.ps1` L851–959: `/api/fleet/runtimes` (L851), `/register` (L857), `/{id}/heartbeat` (L878), `/{id}/deregister` (L900), `/{id}/commands/{cid}/result` (L917), `/{id}/proxy/api/...` (L940). Note the CSRF gate at L806–813 — POSTs need `X-Dotbot-Request: 1` **unless** the URL matches `/api/fleet/runtimes/*` *and* control-plane auth passes. A new `/api/fleet/{instance_id}/decisions` route would not match that prefix and would be rejected as `403 Missing CSRF header` unless L808 is widened.

**Outpost client.** `src/runtime/Modules/Dotbot.Runtime/Private/ControlPlaneClient.psm1` (254 lines) is what #544 actually shipped. `Get-ControlPlaneSettings` (L12–51) reads `settings.control_plane` or the `DOTBOT_MOTHERSHIP_URL` / `DOTBOT_MOTHERSHIP_API_KEY` env pair. `Invoke-ControlPlaneRequest` (L94–120) is the generic signed-request helper a `Sync-Decisions` would call. Registration/heartbeat/deregistration POST at L174, L189, L194, L241.

Critically, the issue's `{instance_id}` already has a concrete meaning — `Get-RuntimeRegistrationPayload` (L53–92) sets `runtime_id` to the workspace instance GUID from `.bot/.control/settings.json`:

```powershell
# ControlPlaneClient.psm1:70-71
if (-not $instanceId -and (Get-Command Get-OrCreateWorkspaceInstanceId -ErrorAction SilentlyContinue)) {
    try { $instanceId = Get-OrCreateWorkspaceInstanceId -SettingsPath $settingsPath } catch { $null = $_ }
}
```

(`Get-OrCreateWorkspaceInstanceId` is defined at `src/runtime/Modules/Dotbot.Core/Dotbot.Core.psm1:206`.)

**Settings.** `content/settings/settings.default.json:96–101` already ships the neighbouring block:

```json
"control_plane": { "enabled": false, "url": "", "api_key": "", "heartbeat_seconds": 5 }
```

**Delivery.** `src/server-dotnet/src/Dotbot.Server/Services/Delivery/DeliveryOrchestrator.cs` (428 lines) exists, with Teams/Email/Jira/Slack providers alongside it. But its entry point is question-shaped, not generic:

```csharp
// DeliveryOrchestrator.cs:48-53
public async Task<List<InstanceRecipient>> DeliverToAllAsync(
    QuestionInstance instance, QuestionTemplate template,
    CreateInstanceRequest request, CancellationToken ct)
```

It resolves recipients through `UserResolverService`, mints magic links via `MagicLinkService`, and builds bodies through `NotificationSummaryBuilder` — all keyed to a `QuestionTemplate`. There is no decision-shaped payload path into it.

**UI.** `src/ui/static/index.html:72` has a Decisions tab; the pane is at L603 onward, driven by `src/ui/static/modules/decisions.js` (408 lines, `_loadDecisions` fetches `/api/decisions`). This is the *project* dashboard, project-local, with no fleet dimension. Studio (`src/studio-ui/src/client/components/`) is a workflow-graph editor — `Canvas.tsx`, `TaskNode.tsx`, `WorkflowPicker.tsx`, `PropertiesPanel.tsx` — with no decision surface at all.

## Already Built

- **The decision record already carries `impact` and `stakeholders`** — the two fields the auto-sync trigger keys on. `DecisionAPI.psm1:171,177`; MCP twin at `decision-create/script.ps1:61,67`. `impact` is validated against `high|medium|low` (`DecisionAPI.psm1:130`).
- **Outpost→Mothership transport exists end to end.** Registration, heartbeat, deregistration and a signed request helper are in `ControlPlaneClient.psm1:94–254`; the receiving side is `FleetAPI.psm1:88–153` and `server.ps1:851–938`. A `Sync-Decisions` function has a working `Invoke-ControlPlaneRequest` to sit on.
- **Fleet auth and atomic JSON storage are in place** — `Test-FleetControlPlaneAuth` (`FleetAPI.psm1:44`) and `Write-FleetJson` (`FleetAPI.psm1:76`). A Mothership decision store can reuse both.
- **`{instance_id}` is already a real, stable identifier** — the workspace GUID, already sent as `runtime_id` on every registration (`ControlPlaneClient.psm1:65–71`).
- **Settings scaffolding exists** — `control_plane.{enabled,url,api_key,heartbeat_seconds}` at `content/settings/settings.default.json:96–101`. New sync keys extend an existing block rather than creating one.
- **A delivery fan-out with Teams/Email/Jira/Slack providers exists** — `Services/Delivery/`, orchestrated by `DeliveryOrchestrator.cs`.
- **A Decisions tab exists in the dashboard** — `index.html:72`, `decisions.js` — but as a project-local view (see Dependency Reality).

## Genuinely Absent

- **`POST /api/fleet/{instance_id}/decisions`** — no such route. The fleet switch in `server.ps1` handles only `/api/fleet/runtimes/*` (L851–959), and the CSRF exemption at L808 is written against that literal prefix, so a sibling `/api/fleet/{id}/decisions` path is actively blocked until L808 is widened.
- **A Mothership decision store** — nothing. The issue says SQLite; **there is no SQLite anywhere in the repo** (`grep -rln 'Sqlite|DbContext'` over `src/server-dotnet` `.cs`/`.csproj` returns nothing). Every store in the codebase is JSON-on-disk. Adopting SQLite would be a new dependency and a new persistence idiom, not a reuse.
- **`GET /api/fleet/decisions`** — no aggregation endpoint, and no cross-outpost read path of any kind. The only Mothership→outpost read is the proxy (`FleetAPI.psm1:327`), whose path allowlist (L195–213) excludes decisions.
- **`FleetController` / `DecisionRoutingController.cs`** — neither exists, and neither can be added as described. `src/server-dotnet/src/Dotbot.Server/` has **no `Controllers/` directory at all**; it is minimal-API (`Program.cs`) and holds only the question/answer service. The fleet layer is PowerShell (`FleetAPI.psm1` + `server.ps1`), a different process in a different language. The issue's server-side plan targets an architecture the repo does not have.
- **`MothershipClient.psm1`** — does not exist. The only occurrence in the tree is a prose diagram in `docs/specs/PRD-029-expand-question-service.md:342`. #544 landed this as `ControlPlaneClient.psm1`; the issue was written against the older name.
- **`Sync-Decisions`, auto-sync-on-create, and `force: true`** — absent. `git log -S'Sync-Decisions'` and `git log -S'DecisionRoutingController'` over `src/` both return zero commits. Neither `New-Decision` (`DecisionAPI.psm1:111`) nor the MCP `Invoke-DecisionCreate` has any post-write hook.
- **`dotbot decision sync --id <id>`** — there is no `decision` command at all. The dispatcher in `bin/dotbot.ps1` knows `status`, `go`, `studio`, `doctor`, `serve`, `runtime`, `runtime-status`, `logs`, `prune-branches` (L847), `update` (L852), `help` (L853); anything else hits the `default` arm at L857 and exits 1. `src/cli/` has no decision script.
- **`version` field, `409` handling, and audit log** — none of it. `Update-Decision` (`DecisionAPI.psm1:191`) rewrites in place and `Set-DecisionStatus` (L233) deletes the source file after moving it (L288), so prior state is destroyed today. "Audit log preserves both conflicting versions" requires a retention mechanism that does not exist. Adding `version` means touching **both** writers (`DecisionAPI.psm1:161` and `decision-create/script.ps1:51`) plus every in-place mutation path.
- **Decision-shaped delivery** — `DeliveryOrchestrator.DeliverToAllAsync` (L48) takes `QuestionInstance` + `QuestionTemplate`. Routing a decision through it needs either a decision→question adapter or a new orchestrator entry point; "route via existing `DeliveryOrchestrator`" understates this.
- **Stakeholder resolution** — no People registry. A grep for `people` / `team_members` / `roles` across `Dotbot.Settings` and `src/ui/modules/` returns nothing. The issue's stated fallback (plain email list) is the only viable path.
- **Test coverage** — `tests/Test-Runtime.ps1:524–551` covers fleet auth and `Register-FleetRuntime`, which is the pattern to extend. There is no decision-sync or decision-conflict test anywhere.

## Dependency Reality

- **#544 — "Fleet server: MothershipClient rename, registration & heartbeat" — CLOSED 2026-08-20. Genuinely done.** Verified in code, not just by state: registration and heartbeat round-trip through `ControlPlaneClient.psm1:161–229` → `server.ps1:857,878` → `FleetAPI.psm1:88,120`, and `tests/Test-Runtime.ps1:537–551` exercises it. Note the rename landed as **`ControlPlaneClient.psm1`**, not `MothershipClient.psm1` — so #596's "Add `Sync-Decisions` to `MothershipClient.psm1`" names a file that no longer exists. The outpost-must-be-registered precondition is satisfiable.

- **#547 — CLOSED 2026-08-20, but it does not deliver what #596 assumes.** #596 cites it as "Decisions tab in the dashboard surfaces synced decisions"; its actual title is **"Fleet dashboard: UI scaffolding with mock data"**, and what shipped is `src/ui/static/modules/fleet.js` — an 89-line runtime *picker* (a `<select>` populated from `/api/fleet/runtimes`, persisted to `localStorage`, reloading the page on change). There is no fleet dashboard with tabs. The Decisions tab that exists (`index.html:72`, `decisions.js`) is the project-local view and reads project-local `/api/decisions`. **There is no surface for synced decisions to appear in.** The proposal must either build that surface or scope it out explicitly.

- **#98 — "Project team and roles (v4 phase 14)" — OPEN, unbuilt.** No people/roles registry exists in the codebase. #596 already marks it optional with an email-list fallback, so this does not block — but the fallback is the only path, and stakeholder resolution should be designed as email-only for now.

- **#95 — "Mothership AlertService — fleet health stale detection and alert delivery" — OPEN.** Listed under References, not Dependencies. Worth noting because it is the other prospective consumer of a Mothership-side delivery path; the two issues will contend over the same routing seam.

**Net:** the transport dependency (#544) is real and usable. The UI dependency (#547) is closed but hollow relative to what #596 expects from it. The server-side plan (a .NET `FleetController` writing to SQLite) does not match the repo — the fleet layer is PowerShell and file-backed. The proposal will need to reconcile that before anything else.

## Affected Files

| Path | Role |
|---|---|
| `src/ui/modules/FleetAPI.psm1` | Mothership fleet registry, auth, atomic JSON writes, proxy allowlist — where a decision store and ingest handler would live |
| `src/ui/server.ps1` | HTTP dispatch: fleet routes L851–959, decision routes L2695–2775, CSRF gate L806–813 that must widen for a new fleet sub-path |
| `src/ui/modules/DecisionAPI.psm1` | Canonical decision record shape, create/update/status transitions — where `version`, audit retention and the sync trigger attach |
| `src/mcp/tools/decision-create/script.ps1` | Second, independent decision writer — must stay in lockstep with any record-shape change |
| `src/runtime/Modules/Dotbot.Runtime/Private/ControlPlaneClient.psm1` | Outpost control-plane client (the real `MothershipClient`) — host for `Sync-Decisions` |
| `src/runtime/Modules/Dotbot.Core/Dotbot.Core.psm1` | `Get-OrCreateWorkspaceInstanceId` (L206) — source of the `{instance_id}` in the endpoint path |
| `content/settings/settings.default.json` | `control_plane` block L96–101 — where sync toggles/thresholds belong |
| `bin/dotbot.ps1` | CLI dispatcher — needs a `decision` arm for `dotbot decision sync` |
| `src/ui/static/index.html` | Decisions tab L72 and pane L603 onward — the only existing decision surface |
| `src/ui/static/modules/decisions.js` | Decisions list/modal client — conflict diff UI would extend this, not Studio |
| `src/ui/static/modules/fleet.js` | What #547 actually shipped: a runtime picker, not a fleet dashboard |
| `src/server-dotnet/src/Dotbot.Server/Services/Delivery/DeliveryOrchestrator.cs` | Question-shaped delivery fan-out; needs an adapter to carry decision payloads |
| `tests/Test-Runtime.ps1` | Existing fleet coverage L524–551 — the pattern for sync/conflict tests |
